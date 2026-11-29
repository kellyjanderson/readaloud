#!/usr/bin/env ruby
# Launch a route-aware Read Aloud bundle without changing the Mac's audio output.
require 'json'
require 'open3'

module BlackHoleQA
  UID = 'BlackHole16ch_UID'
  NAME = 'BlackHole 16ch'

  def self.launch_command(bundle)
    version, status = Open3.capture2e('/usr/bin/plutil', '-extract', 'ReadAloudQAOutputRoutingVersion',
                                      'raw', '-o', '-', File.join(bundle, 'Contents/Info.plist'))
    abort 'Rebuild Read Aloud with QA output routing before using BlackHole.' unless status.success? && version.strip == '1'

    inventory, status = Open3.capture2('/usr/sbin/system_profiler', '-json', 'SPAudioDataType')
    abort 'Could not inspect audio devices.' unless status.success?
    devices = JSON.parse(inventory).fetch('SPAudioDataType').flat_map { |group| group.fetch('_items', []) }
    unless devices.any? { |d| d['_name'] == NAME && d['coreaudio_device_output'].to_i == 16 && d['coreaudio_device_input'].to_i == 16 }
      abort 'BlackHole 16ch is unavailable. Enable the driver before starting this test.'
    end
    ['/usr/bin/open', '-g', '-n', '-a', bundle, '--env', "READALOUD_QA_OUTPUT_DEVICE_UID=#{UID}"]
  end
end

if $PROGRAM_NAME == __FILE__
  abort 'Usage: open_blackhole_qa.rb [APP_BUNDLE [DOCUMENT]]' if ARGV.size > 2
  default_bundle = File.expand_path('../build/macos/Build/Products/Release/read_aloud.app', __dir__)
  bundle = File.expand_path(ARGV[0] || default_bundle)
  document = File.realpath(ARGV[1]) if ARGV[1]
  exec(*BlackHoleQA.launch_command(bundle), *Array(document))
end
