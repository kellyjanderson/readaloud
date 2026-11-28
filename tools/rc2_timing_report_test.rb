require 'minitest/autorun'
require_relative 'rc2_timing_report'

class Rc2TimingReportTest < Minitest::Test
  def receipt
    {'schema' => 'readaloud-rc2-timing-v1', 'candidate' => {
      'commit' => 'fixture', 'binary_sha256' => 'a' * 64, 'host' => 'fixture M5',
      'architecture' => 'arm64', 'build_mode' => 'release',
      'entrypoint' => 'lib/main.dart', 'capture_route' => 'fixture loopback'
    }, 'cases' => [{'id' => 'fixture', 'condition' => 'fresh', 'fixture_sha256' => 'b' * 64,
      'trials' => 10.times.map { |i| {'id' => i.to_s, 'valid' => true,
        'clock_domain' => 'fixture monotonic', 'launch_us' => 1000,
        'first_interactive_us' => 100_000, 'play_us' => 110_000,
        'first_pcm_us' => 500_000, 'audible_us' => 1_001_000,
        'input_ack_us' => 10_000, 'max_main_stall_us' => 20_000,
        'environment' => 'synthetic unit-test data; not app evidence',
        'output_evidence' => {'path' => 'fixture.wav', 'sha256' => 'c' * 64,
          'route' => 'fixture', 'basis' => 'recorded-output',
          'clock_mapping' => 'fixture', 'onset_method' => 'fixture'}} }}]}
  end

  def trials(input)
    input['cases'].first['trials']
  end

  def test_reports_all_samples_and_nearest_rank_percentiles
    result = Rc2TimingReport.evaluate(receipt)
    assert_equal 'pass', result[:verdict]
    assert_equal [1000.0] * 10, result[:cases].first[:launch_to_audible][:samples_ms]
    assert_equal 1000.0, result[:cases].first[:launch_to_audible][:p99_ms]
  end

  def test_slow_launch_is_reported_without_a_timing_failure
    input = receipt
    trials(input).last['audible_us'] = 44_476_000
    result = Rc2TimingReport.evaluate(input)
    assert_equal 'pass', result[:verdict]
    assert_equal 44_475.0, result[:cases].first[:launch_to_audible][:max_ms]
  end

  def test_pcm_or_player_callback_cannot_replace_actual_output
    input = receipt
    trials(input).first.delete('audible_us')
    assert_equal 'fail', Rc2TimingReport.evaluate(input)[:verdict]
    trials(input).first['audible_us'] = 900_000
    trials(input).first['output_evidence']['basis'] = 'player-callback'
    assert_equal 'fail', Rc2TimingReport.evaluate(input)[:verdict]
  end

  def test_invalid_attempts_remain_visible_and_one_valid_sample_is_enough
    input = receipt
    trials(input).replace(trials(input).first(2))
    trials(input).first.merge!('valid' => false, 'invalid_reason' => 'missing input')
    result = Rc2TimingReport.evaluate(input)
    assert_equal 'pass', result[:verdict]
    assert_equal 'invalid', result[:cases].first[:trials].first[:verdict]
    trials(input).pop
    assert_equal 'fail', Rc2TimingReport.evaluate(input)[:verdict]
  end

  def test_out_of_order_clock_invalid_input_duration_and_missing_environment_fail
    %w[clock_domain environment].each do |key|
      input = receipt
      trials(input).first.delete(key)
      assert_equal 'fail', Rc2TimingReport.evaluate(input)[:verdict]
    end
    input = receipt
    trials(input).first['play_us'] = 1
    assert_equal 'fail', Rc2TimingReport.evaluate(input)[:verdict]
    input = receipt
    trials(input).first['max_main_stall_us'] = -1
    assert_equal 'fail', Rc2TimingReport.evaluate(input)[:verdict]
  end

  def test_input_timing_is_optional_and_has_no_cutoff
    input = receipt
    trials(input).first.merge!('input_ack_us' => 500_000, 'max_main_stall_us' => 800_000)
    trials(input).last.delete('input_ack_us')
    trials(input).last.delete('max_main_stall_us')
    result = Rc2TimingReport.evaluate(input)
    assert_equal 'pass', result[:verdict]
    assert_equal({'input_ack_us' => 500_000, 'max_main_stall_us' => 800_000},
                 result[:cases].first[:trials].first[:input_durations_us])
    assert_empty result[:cases].first[:trials].last[:input_durations_us]
  end

  def test_empty_matrix_and_non_native_debug_build_fail
    input = receipt
    input['cases'] = []
    assert_equal 'fail', Rc2TimingReport.evaluate(input)[:verdict]
    input = receipt
    input['candidate']['build_mode'] = 'debug'
    assert_equal 'fail', Rc2TimingReport.evaluate(input)[:verdict]
  end

  def test_post_launch_intake_uses_document_open_clock_without_erasing_launch
    input = receipt
    input['cases'].first['scenario'] = 'document-open'
    trials(input).each do |trial|
      trial.merge!('document_open_us' => 10_000_000, 'play_us' => 10_100_000,
                   'first_pcm_us' => 10_500_000, 'audible_us' => 11_000_000)
    end
    result = Rc2TimingReport.evaluate(input)
    assert_equal 'pass', result[:verdict]
    assert_equal 1000.0, result[:cases].first[:document_open_to_audible][:max_ms]
    assert_equal 10_999.0, result[:cases].first[:launch_to_audible][:max_ms]
    trials(input).first.delete('document_open_us')
    assert_equal 'fail', Rc2TimingReport.evaluate(input)[:verdict]
  end

  def test_slow_document_loads_are_reported_without_a_timing_failure
    input = receipt
    input['cases'].first.merge!('scenario' => 'document-open', 'condition' => 'radoc')
    trials(input).each do |trial|
      trial.merge!('document_open_us' => 20_000_000, 'play_us' => 20_100_000,
                   'first_pcm_us' => 20_500_000, 'audible_us' => 60_000_000)
    end
    reusable = Rc2TimingReport.evaluate(input)
    assert_equal 'pass', reusable[:verdict]
    assert_equal 'reusable', reusable[:cases].first[:load_class]
    assert_equal 40_000.0, reusable[:cases].first[:document_open_to_audible][:max_ms]

    input['cases'].first['load_class'] = 'first-load'
    first_load = Rc2TimingReport.evaluate(input)
    assert_equal 'pass', first_load[:verdict]
    assert_equal 'first-load', first_load[:cases].first[:load_class]
    assert_equal 40_000.0, first_load[:cases].first[:document_open_to_audible][:max_ms]
  end

  def test_prefetching_pcm_before_play_is_allowed_but_audio_before_play_fails
    input = receipt
    trials(input).first['first_pcm_us'] = 50_000
    assert_equal 'pass', Rc2TimingReport.evaluate(input)[:verdict]
    trials(input).first['audible_us'] = 109_999
    assert_equal 'fail', Rc2TimingReport.evaluate(input)[:verdict]
  end
end
