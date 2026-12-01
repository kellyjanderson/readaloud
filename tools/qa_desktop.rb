# Host-local identity of the Mission Control desktop shared by QA checkouts.
require 'json'
require 'open3'
require 'fileutils'
require 'tempfile'

module QADesktop
  DIRECTORY = File.expand_path('~/Library/Application Support/Read Aloud QA')
  CONFIG = File.join(DIRECTORY, 'desktop-uuid')
  ENVIRONMENT_KEY = 'READALOUD_QA_DESKTOP_UUID'

  def self.inventory
    plist, status = Open3.capture2('/usr/bin/defaults', 'export', 'com.apple.spaces', '-')
    abort 'Could not read the Mission Control desktop list.' unless status.success?
    json, status = Open3.capture2('/usr/bin/plutil', '-convert', 'json', '-o', '-', '-', stdin_data: plist)
    abort 'Could not decode the Mission Control desktop list.' unless status.success?
    displays = JSON.parse(json).dig('SpacesDisplayConfiguration', 'Management Data', 'Monitors')
    abort 'Mission Control desktop information is unavailable.' unless displays.is_a?(Array) && !displays.empty?
    displays.to_h do |display|
      desktops = display.fetch('Spaces').select { |space| space['type'] == 0 }
      [display.fetch('Display Identifier'), desktops.map { |space| space.fetch('uuid') }]
    end
  end

  def self.configured
    File.read(CONFIG).strip if File.file?(CONFIG)
  end

  def self.new_desktop(before, after)
    return unless before.keys.sort == after.keys.sort
    original = before.values.flatten
    current = after.values.flatten
    added = current - original
    added.first if (original - current).empty? && added.one?
  end

  def self.setup
    FileUtils.mkdir_p(DIRECTORY, mode: 0700)
    File.open(File.join(DIRECTORY, 'setup.lock'), File::RDWR | File::CREAT, 0600) do |lock|
      abort 'Another QA desktop setup is in progress.' unless lock.flock(File::LOCK_EX | File::LOCK_NB)
      before = inventory
      return if configured && before.values.flatten.include?(configured)
      abort 'Could not open Mission Control.' unless system('/usr/bin/open', '-a', 'Mission Control')
      automatic = before.size == 1 && system('/usr/bin/swift', File.join(__dir__, 'add_qa_desktop.swift'))
      if automatic
        warn 'QA desktop added. Press Escape to return to your original desktop.'
      else
        warn 'In Mission Control, click + once to create the QA desktop, then press Escape.'
      end
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 120
      loop do
        uuid = new_desktop(before, inventory)
        if uuid
          Tempfile.create('desktop-', DIRECTORY) do |file|
            file.puts(uuid)
            file.close
            File.rename(file.path, CONFIG)
          end
          return
        end
        abort 'No new desktop was identified. Run --setup-desktop again.' if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
        sleep 0.5
      end
    end
  end

  def self.process_environment(bundle, background_only: true)
    version, status = Open3.capture2e('/usr/bin/plutil', '-extract', 'ReadAloudQADesktopRoutingVersion',
                                      'raw', '-o', '-', File.join(bundle, 'Contents/Info.plist'))
    abort 'Rebuild Read Aloud with QA desktop routing before launching a windowed test.' unless status.success? && version.strip == '2'
    uuid = configured
    abort 'Set up the test desktop with tools/open_blackhole_qa.rb --setup-desktop.' unless uuid && inventory.values.flatten.include?(uuid)
    environment = {ENVIRONMENT_KEY => uuid}
    environment['READALOUD_QA_BACKGROUND_ONLY'] = '1' if background_only
    environment
  end

  def self.background_open_command(bundle, new_instance: true, environment: process_environment(bundle, background_only: false))
    environment_arguments = environment.flat_map { |key, value| ['--env', "#{key}=#{value}"] }
    ['/usr/bin/open', '-g', *(new_instance ? ['-n'] : []), '-a', bundle, *environment_arguments]
  end
end

if $PROGRAM_NAME == __FILE__
  app = File.expand_path(ARGV.shift || '')
  abort 'Usage: ruby tools/qa_desktop.rb APP_EXECUTABLE [ARGUMENT ...]' unless File.file?(app) && File.executable?(app)
  bundle = File.expand_path('../..', File.dirname(app))
  exec(QADesktop.process_environment(bundle), [app, app], *ARGV)
end
