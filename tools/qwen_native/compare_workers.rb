#!/usr/bin/env ruby
# Render the same short voice fixture with each resident worker. This
# writes WAVs only. It does not open the app or use an audio output device.
require 'base64'
require 'digest'
require 'fileutils'
require 'json'
require 'open3'
require 'timeout'

ROOT = File.expand_path('../..', __dir__)
CUSTOM_VOICE = ENV.key?('READALOUD_QWEN_CUSTOMVOICE_N01_FIXTURE')
MODEL_ID = CUSTOM_VOICE ? 'qwen3_tts_1_7b' : 'qwen3_tts_base_1_7b'
REPOSITORY = "mlx-community/Qwen3-TTS-12Hz-1.7B-#{CUSTOM_VOICE ? 'CustomVoice' : 'Base'}-bf16"
REVISION = CUSTOM_VOICE ? '52f4770fd9726457eae3d3b6aa92047a25a10776' : 'a6eb4f68e4b056f1215157bb696209bc82a6db48'
BASE_FIXTURE = [
  ['library_ava', 'The morning train had already left. Wait by the oak tree.'],
  ['library_ben', 'The morning train had already left. Bring the silver key.'],
  ['library_ava', 'The morning train had already left. Ring the bronze bell.']
].freeze
PRESETS = %w[Ryan Aiden Vivian Serena Dylan Eric Uncle_Fu Ono_Anna Sohee].freeze
FIXTURE = if CUSTOM_VOICE
            source = JSON.parse(File.read(ENV.fetch('READALOUD_QWEN_CUSTOMVOICE_N01_FIXTURE')))
            mapping = { 'audrey' => 'Vivian', 'ben' => 'Ryan' }
            raise 'Expected the original Audrey/Ben/Audrey N01 sequence' unless source.map(&:first) == %w[audrey ben audrey]

            source.map { |voice, text| [mapping.fetch(voice), text] } +
              PRESETS.map { |voice| [voice, 'The autumn market opens early, beside the station.'] }
          else
            BASE_FIXTURE
          end.freeze
PROFILE = '(version 1) (allow default) (deny network*) (deny file-write* (subpath (param "MODEL_HUB")))'
LIMIT = 12_000_000_000

def now
  Process.clock_gettime(Process::CLOCK_MONOTONIC)
end

def outcome(log, output, hub, command)
  env = { 'HF_HUB_OFFLINE' => '1', 'TRANSFORMERS_OFFLINE' => '1',
          'HF_HOME' => output, 'TMPDIR' => output, 'PYTHONDONTWRITEBYTECODE' => '1' }
  launch = ['/usr/bin/time', '-l', '/usr/bin/sandbox-exec', '-D', "MODEL_HUB=#{hub}", '-p', PROFILE, *command]
  result = nil
  Open3.popen3(env, *launch, chdir: output, pgroup: true) do |input, response, diagnostic, child|
    collector = Thread.new { File.open(log, 'wb') { |file| IO.copy_stream(diagnostic, file) } }
    begin
      result = yield(input, response)
      raise "Worker #{child.pid} did not exit" unless child.join(15)
      raise "Worker #{child.pid} failed, see #{log}" unless child.value.success?
    ensure
      if child.alive?
        begin
          Process.kill('TERM', -child.pid)
          Process.kill('KILL', -child.pid) unless child.join(3)
        rescue Errno::ESRCH
          # The wrapper exited before the signal reached its process group.
        end
        child.join
      end
      collector.join
    end
  end
  stats = File.read(log)
  result.merge('peakFootprintBytes' => stats[/^\s*(\d+)\s+peak memory footprint/, 1]&.to_i)
end

# Frames before terminal success are provisional. Callers publish WAVs only
# when a successful terminal frame also confirms complete output.
def exchange(input, response, command)
  started = now
  observed = {}
  input.puts(JSON.generate(command))
  input.flush
  Timeout.timeout(140) do
    while (line = response.gets)
      frame = JSON.parse(line)
      if frame.key?('ok')
        raise(frame['message'] || frame['error'] || 'Worker refused command') unless frame['ok']

        return [frame, observed.merge('completeSeconds' => now - started)]
      end
      if frame['type'] == 'progress'
        (observed['progress'] ||= []) << frame
      elsif frame['type'] == 'pcm' || frame['type'] == 'audioPacket'
        observed['firstPCMSeconds'] ||= now - started
        yield(frame)
      end
    end
  end
  raise 'Worker closed its pipe before terminal success'
end

def wav(path, pcm, rate)
  raise 'Empty or unaligned PCM' if pcm.empty? || pcm.bytesize.odd?
  header = ['RIFF', pcm.bytesize + 36, 'WAVEfmt ', 16, 1, 1, rate,
            rate * 2, 2, 16, 'data', pcm.bytesize].pack('a4Va8VvvVVvva4V')
  File.binwrite(path, header + pcm)
end

def render(hub, snapshot, output, provider, command, references)
  native = provider == 'native'
  outcome("#{output}/#{provider}.log", output, hub, command) do |input, response|
    start = now
    load = if native
             { op: 'load', modelId: MODEL_ID, checkpoint: "#{REPOSITORY}@#{REVISION}",
               modelDirectory: snapshot, memoryLimitBytes: LIMIT, reportProgress: CUSTOM_VOICE }
           else
             { command: 'load', id: 'load', modelId: MODEL_ID, modelPath: snapshot,
               privateCachePath: output, runtimeMemoryLimitBytes: LIMIT }
           end
    load_reply, load_timing = exchange(input, response, load)
    load_seconds = now - start
    renders = FIXTURE.each_with_index.map do |(voice, text), index|
      render_dir = "#{output}/#{provider}-#{index + 1}"
      Dir.mkdir(render_dir)
      path = "#{render_dir}/speech.wav"
      token = "#{provider}-#{index + 1}"
      params = { text: text, language: 'en' }
      reference = references[voice]
      if reference
        params.merge!(referenceAudioPath: reference.fetch('path'), referenceText: reference.fetch('referenceText'))
      end
      request = if native
                  params.merge(op: 'synthesize', renderToken: token, voiceId: voice)
                else
                  params.merge(command: 'synthesize', id: token, voice: voice, modelId: MODEL_ID,
                               outputPath: path, enableAudioPackets: true, sessionId: 'comparison',
                               generationId: 'comparison', chunkId: token, synthesisIdentity: token,
                               bindingFingerprint: reference&.fetch('sha256') || Digest::SHA256.hexdigest(voice), bindingRevision: 1)
                end
      pcm = ''.b
      reply, timings = exchange(input, response, request) do |frame|
        if native
          raise 'Unexpected PCM format' unless frame.values_at('sampleRate', 'channels') == [24_000, 1]
          pcm << Base64.strict_decode64(frame.fetch('pcm'))
        end
      end
      wav(path, pcm, 24_000) if native
      timings.merge('voice' => voice, 'text' => text, 'wav' => path, 'wavBytes' => File.size(path),
                    'mlxPeakBytes' => reply['peakMemoryBytes'])
    end
    exchange(input, response, native ? { op: 'shutdown' } : { command: 'shutdown', id: 'shutdown' })
    { 'loadSeconds' => load_seconds, 'loadMLXPeakBytes' => load_reply['peakMemoryBytes'],
      'loadProgress' => load_timing['progress'], 'renders' => renders }
  end
end

abort 'usage: compare_workers.rb NATIVE_WORKER MLX_PYTHON AUTHORIZED_HUB NEW_OUTPUT_DIRECTORY' unless ARGV.size == 4
worker, python, hub, output = ARGV.map { |item| File.absolute_path(item) }
hub = File.realpath(hub)
snapshot = File.join(hub, "models--#{REPOSITORY.gsub('/', '--')}", 'snapshots', REVISION)
abort "Missing exact model snapshot at #{snapshot}" unless File.directory?(snapshot)
abort 'Place comparison output outside of the protected hub' if output.start_with?("#{hub}/") || output == hub
Dir.mkdir(output, 0o700)
references = JSON.parse(File.read("#{ROOT}/assets/voice_library/library.json")).fetch('voices').to_h do |ref|
  [ref.fetch('id'), ref]
end
references = references.slice(*FIXTURE.map(&:first).uniq)
references.each_value do |ref|
  path = File.join(ROOT, ref.fetch('asset'))
  abort "Reference hash mismatch at #{path}" unless Digest::SHA256.file(path).hexdigest == ref.fetch('sha256')
  ref['path'] = path
end
report_path = "#{output}/comparison.json"
report = { 'checkpoint' => "#{REPOSITORY}@#{REVISION}", 'references' => references }
if CUSTOM_VOICE
  report['n01FixtureSHA256'] = Digest::SHA256.file(ENV.fetch('READALOUD_QWEN_CUSTOMVOICE_N01_FIXTURE')).hexdigest
end
[['native', [worker]], ['python', [python, "#{ROOT}/assets/mlx_tts_worker.py"]]].each do |provider, command|
  report[provider] = render(hub, snapshot, output, provider, command, references)
  File.write(report_path, JSON.pretty_generate(report) + "\n")
end
puts report_path
