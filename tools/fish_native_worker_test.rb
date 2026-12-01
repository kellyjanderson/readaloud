require 'json'
require 'minitest/autorun'
require 'open3'
require 'timeout'
require 'tmpdir'

# Exercise the real worker's admission without loading any weights. The broken
# config can be reached only after the worker accepts the exact profile/pin.
class FishNativeWorkerTest < Minitest::Test
  WORKER = ENV.fetch('READALOUD_FISH_NATIVE_WORKER') do
    File.expand_path('../.readaloud-tools/fish-worker/worker/.build/release/FishNativeWorker', __dir__)
  end
  CHECKPOINTS = JSON.parse(File.read(File.expand_path('../assets/fish_drama_models.json', __dir__))).to_h do |id, model|
    [id, "#{model.fetch('repo')}@#{model.fetch('revision')}"]
  end.freeze

  def test_each_catalog_pin_reaches_the_pinned_sdk
    CHECKPOINTS.each do |id, checkpoint|
      assert_match(/Invalid Fish Audio config/, load_model(id, checkpoint).fetch('message'), id)
    end
  end

  def test_only_original_four_bit_accepts_a_bare_revision
    CHECKPOINTS.each do |id, checkpoint|
      message = load_model(id, checkpoint.split('@').last).fetch('message')
      if id == 'fish_drama3_4bit'
        assert_match(/Invalid Fish Audio config/, message)
      else
        assert_match(/verified Fish checkpoint/, message, id)
      end
    end
  end

  def test_profile_rejects_mismatched_pin_before_loading
    eight_bit_checkpoint = CHECKPOINTS.fetch('fish_drama3_8bit')
    assert_match(/verified Fish checkpoint/, load_model('fish_drama3', eight_bit_checkpoint).fetch('message'))
    assert_match(/verified Fish checkpoint/, load_model('fish_drama3_8bit', "#{eight_bit_checkpoint}0").fetch('message'))
    assert_match(/verified Fish checkpoint/, load_model('unknown', eight_bit_checkpoint).fetch('message'))
  end

  def test_memory_ceiling_applies_to_every_profile
    CHECKPOINTS.each do |id, checkpoint|
      assert_match(/admitted Fish memory limit/,
                   load_model(id, checkpoint, limit: 100_000_000_001).fetch('message'), id)
    end
  end

  private

  def load_model(id, checkpoint, limit: 100_000_000_000)
    Dir.mktmpdir('fish-native-worker-test') do |dir|
      File.write(File.join(dir, 'config.json'), '{}')
      begin
        stdin, stdout, child = Open3.popen2(WORKER)
        stdin.puts JSON.generate(op: 'load', modelId: id, checkpoint: checkpoint,
                                 modelDirectory: dir, memoryLimitBytes: limit)
        reply = Timeout.timeout(10) { JSON.parse(stdout.readline) }
        assert_equal false, reply.fetch('ok')

        stdin.puts JSON.generate(op: 'shutdown')
        assert_equal({ 'ok' => true }, Timeout.timeout(10) { JSON.parse(stdout.readline) })
        assert Timeout.timeout(10) { child.value.success? }
        reply
      ensure
        stdin&.close
        stdout&.close
        if child&.alive? && !child.join(10)
          Process.kill('KILL', child.pid)
          child.join
        end
      end
    end
  end
end
