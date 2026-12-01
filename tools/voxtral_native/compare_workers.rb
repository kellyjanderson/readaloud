#!/usr/bin/env ruby
# Run the original N01 utterances with equivalent Voxtral presets.
require 'base64'
require 'digest'
require 'json'
require 'open3'
require 'timeout'

ROOT = File.expand_path('../..', __dir__)
MODEL_ID = 'voxtral_4b'
FAST_MODEL_ID = 'voxtral_4b_fast'
CHECKPOINT = 'mlx-community/Voxtral-4B-TTS-2603-mlx-bf16@dd85c02adbae551f5bb29ded35ee60ccdfb90927'
FIXTURE_SHA256 = 'fb607a8922998e2686611c5afb49b87e17f567b5a638e688f6dc5cbbbd1ebaa7'
PRESETS = { 'audrey' => 'casual_female', 'ben' => 'casual_male' }.freeze
SANDBOX = '(version 1) (allow default) (deny network*) (deny file-write* (subpath (param "MODEL_PATH")))'
MEMORY_LIMIT = 24_000_000_000

def now
  Process.clock_gettime(Process::CLOCK_MONOTONIC)
end

def with_worker(command, model, output, name)
  log = File.join(output, "#{name}.log")
  env = { 'HF_HUB_OFFLINE' => '1', 'TRANSFORMERS_OFFLINE' => '1',
          'HF_HOME' => output, 'TMPDIR' => output, 'PYTHONDONTWRITEBYTECODE' => '1' }
  launch = ['/usr/bin/time', '-l', '/usr/bin/sandbox-exec', '-D', "MODEL_PATH=#{model}", '-p', SANDBOX, *command]
  result = Open3.popen3(env, *launch, chdir: output, pgroup: true) do |input, response, stderr, child|
    collector = Thread.new { File.open(log, 'wb') { |file| IO.copy_stream(stderr, file) } }
    begin
      timings = yield(input, response)
      raise "Worker #{child.pid} did not exit" unless child.join(15)
      raise "Worker process failed. See #{log}." unless child.value.success?

      timings
    ensure
      if child.alive?
        begin
          Process.kill('TERM', -child.pid)
          Process.kill('KILL', -child.pid) unless child.join(3)
        rescue Errno::ESRCH
          # The process group exited before the signal reached it.
        end
        child.join
      end
      collector.join
    end
  end
  footprint = File.read(log)[/^\s*(\d+)\s+peak memory footprint/, 1]
  result.merge('peakFootprintBytes' => Integer(footprint))
end

def exchange(input, response, command, accepted: true)
  started = now
  first_pcm = nil
  input.puts(JSON.generate(command))
  input.flush
  Timeout.timeout(150) do
    while (line = response.gets)
      frame = JSON.parse(line)
      if frame.key?('ok')
        unless frame['ok'] == accepted
          raise(frame['message'] || frame['error'] || 'Unexpected worker command result')
        end

        return [frame, { 'completeSeconds' => now - started, 'firstPCMSeconds' => first_pcm }.compact]
      end
      type = frame.fetch('type')
      first_pcm ||= now - started if %w[pcm audioPacket].include?(type)
      yield frame if block_given?
    end
  end
  raise 'Worker closed before terminal success'
end

def write_wav(path, pcm, rate)
  raise 'Empty or unaligned PCM' if pcm.empty? || pcm.bytesize.odd?

  header = ['RIFF', pcm.bytesize + 36, 'WAVEfmt ', 16, 1, 1, rate, rate * 2, 2, 16,
            'data', pcm.bytesize].pack('a4Va8VvvVVvva4V')
  File.binwrite(path, header + pcm)
end

def compare_worker(name, args, model, output, fixture, fast:)
  native = name == 'native'
  with_worker(args, model, output, name) do |input, response|
    bits = fast ? 4 : 0
    load = if native
             { op: 'load', modelId: fast ? FAST_MODEL_ID : MODEL_ID, checkpoint: CHECKPOINT,
               quantizationBits: bits, modelDirectory: model, memoryLimitBytes: MEMORY_LIMIT, reportProgress: true }
           else
             { command: 'load', id: 'load', modelId: MODEL_ID, modelPath: model,
               privateCachePath: output, runtimeMemoryLimitBytes: MEMORY_LIMIT, quantizationBits: bits }
           end
    progress = []
    if native && fast
      # A mismatched precision or pin must be refused before reading any weights.
      [load.merge(quantizationBits: 0), load.merge(checkpoint: 'different-revision')].each do |invalid|
        exchange(input, response, invalid, accepted: false) { raise 'Invalid Fast load reported work' }
      end
    end
    load_reply, timings = exchange(input, response, load) do |frame|
      progress << frame if frame['type'] == 'progress'
    end
    if native
      verification = progress.select { |frame| frame['stage'] == 'modelVerification' }
      counts = verification.map { |frame| frame.fetch('completedUnits') }
      totals = verification.map { |frame| frame.fetch('totalUnits') }.uniq
      raise 'Inconsistent verification progress' unless totals.size == 1 && counts.first == 0 &&
                                                      counts == counts.sort && counts.last == totals.first
      stages = progress.map { |frame| frame.fetch('stage') }.chunk(&:itself).map(&:first)
      expected_stages = %w[modelVerification modelLoading]
      expected_stages << 'modelQuantization' if fast
      raise "Unexpected model load steps: #{stages}" unless stages == expected_stages
      if fast
        conversion = progress.select { |frame| frame['stage'] == 'modelQuantization' }
        count = load_reply.fetch('quantizedModules').size
        values = conversion.map { |frame| frame.fetch('completedUnits') }
        raise 'Inconsistent quantization progress' unless conversion.all? { |frame| frame.fetch('totalUnits') == count } &&
                                                        values.first == 0 && values.last == count &&
                                                        values.each_cons(2).all? { |first, second| first < second }
      end
    end
    renders = fixture.each_with_index.map do |(voice, text), index|
      token = "#{name}-#{index + 1}"
      relative_path = File.join(token, 'speech.wav')
      path = File.join(output, relative_path)
      Dir.mkdir(File.dirname(path))
      request = if native
                  { op: 'synthesize', renderToken: token, text: text, voiceId: voice }
                else
                  { command: 'synthesize', id: token, text: text, voice: voice, modelId: MODEL_ID,
                    outputPath: path, enableAudioPackets: true, sessionId: 'n05e', generationId: 'comparison',
                    chunkId: token, synthesisIdentity: token, bindingFingerprint: voice, bindingRevision: 1 }
                end
      pcm = ''.b
      packet_count = 0
      reply, render_timings = exchange(input, response, request) do |frame|
        if native
          raise 'Unexpected native PCM format' unless frame.values_at('type', 'sampleRate', 'channels') == ['pcm', 24_000, 1]
          packet = Base64.strict_decode64(frame.fetch('pcm'))
          raise 'Unexpected native PCM packet size' unless packet.bytesize.positive? &&
                                                          packet.bytesize.even? && packet.bytesize <= 8192
          pcm << packet
          packet_count += 1
        elsif frame['type'] == 'audioPacket'
          packet_count += 1
        end
      end
      write_wav(path, pcm, 24_000) if native
      raise 'No PCM received' unless packet_count.positive? && render_timings.key?('firstPCMSeconds')

      render_timings.merge('voice' => voice, 'text' => text, 'wav' => relative_path,
                           'wavBytes' => File.size(path), 'sha256' => Digest::SHA256.file(path).hexdigest,
                           'packets' => packet_count, 'mlxPeakBytes' => reply['peakMemoryBytes']).compact
    end
    exchange(input, response, native ? { op: 'shutdown' } : { command: 'shutdown', id: 'shutdown' })
    { 'loadSeconds' => timings.fetch('completeSeconds'), 'mlxLoadPeakBytes' => load_reply['peakMemoryBytes'],
      'mlxLoadActiveBytes' => load_reply['activeMemoryBytes'], 'modelIdentity' => load_reply['modelIdentity'],
      'quantization' => load_reply.slice('quantizationBits', 'quantizationGroupSize', 'quantizationMode', 'quantizedModules'),
      'loadProgress' => progress, 'renders' => renders }.compact
  end
end

fast = ARGV.first == '--fast'
ARGV.shift if fast
abort 'usage: compare_workers.rb [--fast] NATIVE_WORKER MLX_PYTHON MODEL_DIRECTORY N01_FIXTURE NEW_OUTPUT_DIRECTORY' unless ARGV.size == 5
worker, python, model, fixture_path, output = ARGV.map { |item| File.absolute_path(item) }
model = File.realpath(model)
abort 'Output must be outside the protected model directory.' if output == model || output.start_with?("#{model}/")
abort 'Expected the original N01 reference fixture bytes.' unless Digest::SHA256.file(fixture_path).hexdigest == FIXTURE_SHA256
fixture = JSON.parse(File.read(fixture_path)).map { |voice, text| [PRESETS.fetch(voice), text] }
Dir.mkdir(output, 0o700)
report_path = File.join(output, 'comparison.json')
report = { 'checkpoint' => CHECKPOINT, 'fixtureSHA256' => FIXTURE_SHA256,
           'memoryLimitBytes' => MEMORY_LIMIT, 'presets' => PRESETS, 'profile' => fast ? 'fast' : 'full' }
python_script = fast ? File.join(__dir__, 'fast_comparison_probe.py') : File.join(ROOT, 'assets/mlx_tts_worker.py')
[['native', [worker]], ['python', [python, python_script]]].each do |name, command|
  report[name] = compare_worker(name, command, model, output, fixture, fast: fast)
  File.write(report_path, JSON.pretty_generate(report) + "\n")
end
if fast
  native_quantization = report.fetch('native').fetch('quantization')
  python_quantization = report.fetch('python').fetch('quantization')
  unless native_quantization == python_quantization &&
         native_quantization.values_at('quantizationBits', 'quantizationGroupSize', 'quantizationMode') == [4, 64, 'affine'] &&
         native_quantization.fetch('quantizedModules').uniq.size == 208
    abort 'The Swift and Python Voxtral Fast layer sets or quantization differ.'
  end
  report['quantizationMatches'] = true
  File.write(report_path, JSON.pretty_generate(report) + "\n")
end
puts report_path
