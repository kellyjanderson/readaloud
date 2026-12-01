#!/usr/bin/env ruby
require 'fileutils'
require 'json'
require 'open3'
require 'tmpdir'
require 'timeout'
require 'minitest/autorun'

class QwenNativeWorkerTest < Minitest::Test
  WORKER = File.absolute_path(ENV.fetch('READALOUD_QWEN_TEST_WORKER'))
  REPOSITORY_DIRECTORY = 'models--mlx-community--Qwen3-TTS-12Hz-1.7B-Base-bf16'
  REVISION = 'a6eb4f68e4b056f1215157bb696209bc82a6db48'
  CUSTOM_REVISION = '52f4770fd9726457eae3d3b6aa92047a25a10776'
  CONFIG_DIGEST = '7292c06f63ee990989f1fa9475b2df7310f313d1'

  def setup
    @workspace = Dir.mktmpdir('qwen-worker-test')
    @hub = "#{File.realpath(@workspace)}/hub"
    @scratch = "#{@workspace}/scratch"
    @repository = "#{@hub}/#{REPOSITORY_DIRECTORY}"
    @snapshot = "#{@repository}/snapshots/#{REVISION}"
    FileUtils.mkdir_p(["#{@snapshot}/speech_tokenizer", "#{@repository}/blobs", "#{@hub}/blobs", @scratch])
  end

  def teardown
    FileUtils.remove_entry(@workspace)
  end

  def test_rejects_an_imprecise_checkpoint
    assert_match(/verified Qwen bf16 profile pin/, refusal(checkpoint: 'main', reportProgress: true))
  end

  def test_rejects_base_revision_for_customvoice
    assert_match(/verified Qwen bf16 profile pin/, refusal(modelId: 'qwen3_tts_1_7b'))
  end

  def test_rejects_base_directory_for_customvoice
    assert_match(/exact Qwen CustomVoice snapshot/, refusal(modelId: 'qwen3_tts_1_7b', checkpoint: CUSTOM_REVISION))
  end

  def test_customvoice_verifies_its_own_config
    snapshot = "#{@hub}/models--mlx-community--Qwen3-TTS-12Hz-1.7B-CustomVoice-bf16/snapshots/#{CUSTOM_REVISION}"
    FileUtils.mkdir_p("#{snapshot}/speech_tokenizer")
    File.binwrite("#{snapshot}/config.json", 'x' * 5_853)
    assert_match(/Qwen CustomVoice integrity check failed for config.json/,
                 refusal(modelId: 'qwen3_tts_1_7b', checkpoint: CUSTOM_REVISION, modelDirectory: snapshot))
  end

  def test_rejects_a_missing_file
    assert_match(/Missing Qwen Base file config.json/, refusal)
  end

  def test_rejects_same_size_corruption
    File.binwrite("#{@snapshot}/config.json", 'x' * 5317)
    assert_match(/integrity check failed for config.json/, refusal)
  end

  def test_progress_stops_before_completing_a_corrupt_file
    File.binwrite("#{@snapshot}/config.json", 'x' * 5317)
    expected = [{ 'type' => 'progress', 'stage' => 'modelVerification',
                  'completedUnits' => 0, 'totalUnits' => 4_544_210_194 }]
    assert_match(/integrity check failed for config.json/,
                 refusal(reportProgress: true, expected_progress: expected))
  end

  def test_rejects_escape_from_authorized_hub
    outside = "#{@workspace}/outside.json"
    File.binwrite(outside, 'x' * 5317)
    File.symlink(outside, "#{@snapshot}/config.json")
    assert_match(/unapproved link for config.json/, refusal)
  end

  def test_pooled_blob_still_requires_digest_verification
    pooled = "#{@hub}/blobs/test-content"
    File.binwrite(pooled, 'x' * 5317)
    File.symlink(pooled, "#{@repository}/blobs/#{CONFIG_DIGEST}")
    File.symlink("../../blobs/#{CONFIG_DIGEST}", "#{@snapshot}/config.json")
    assert_match(/integrity check failed for config.json/, refusal)
    assert_equal('x' * 5317, File.binread(pooled))
  end

  private

  def refusal(expected_progress: [], **overrides)
    result = nil
    progress = []
    Open3.popen3(WORKER, chdir: @scratch) do |input, output, _, child|
      begin
        request = { op: 'load', modelId: 'qwen3_tts_base_1_7b', checkpoint: REVISION,
                    modelDirectory: @snapshot, memoryLimitBytes: 12_000_000_000 }.merge(overrides)
        input.puts(JSON.generate(request))
        result = Timeout.timeout(10) do
          loop do
            frame = JSON.parse(output.gets)
            break frame if frame.key?('ok')

            progress << frame
          end
        end
        input.puts('{"op":"shutdown"}')
        assert_equal({ 'ok' => true }, Timeout.timeout(10) { JSON.parse(output.gets) })
        assert child.join(10), 'Worker failed to exit normally'
        assert_predicate child.value, :success?
      ensure
        Process.kill('KILL', child.pid) if child.alive?
      end
    end
    assert_equal false, result.fetch('ok')
    assert_equal expected_progress, progress
    assert_empty Dir.children(@scratch)
    result.fetch('message')
  end
end
