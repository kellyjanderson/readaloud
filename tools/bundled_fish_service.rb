# frozen_string_literal: true

require 'json'
require 'open3'
require 'digest'

module BundledFishService
  MACH_LOOKUP = 'com.apple.security.temporary-exception.mach-lookup.global-name'
  SERVICE_PATH = 'Contents/Helpers/FishService'

  def self.capture(*command, stdin_data: '')
    output, error, status = Open3.capture3(*command, stdin_data: stdin_data)
    raise "Inspection failed: #{command.first}: #{error}" unless status.success?
    output
  end

  def self.plist(path, data: '')
    JSON.parse(capture('/usr/bin/plutil', '-convert', 'json', '-o', '-', path, stdin_data: data))
  end

  def self.entitlements(app)
    plist('-', data: capture('/usr/bin/codesign', '-d', '--entitlements', ':-', app))
  end

  def self.registration(info, entitlements, agent)
    client = info.fetch('CFBundleIdentifier')
    name = client + '.fish'
    valid = name.match?(/\A[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+\z/) && name.bytesize <= 128 &&
      info['ReadAloudFishServiceMachName'] == name && info['ReadAloudFishServiceAgentPlist'] == name + '.plist' &&
      !info.key?('ReadAloudFishServiceRequirement') && entitlements[MACH_LOOKUP] == [name] &&
      agent['Label'] == name && agent['MachServices'] == { name => true } &&
      agent['BundleProgram'] == SERVICE_PATH && agent['ProgramArguments'] == %w[FishService --bundled]
    raise 'The reader, signed entitlements and bundled Fish agent must use the same client namespace' unless valid
    { 'client' => client, 'mach_service' => name, 'plist' => name + '.plist', 'program' => SERVICE_PATH }
  end

  def self.artifact(app, relative)
    path = File.join(app, relative)
    raise "Missing bundled speech component: #{relative}" unless File.file?(path) && File.size(path).positive?
    raise "Bundled speech component escapes the app: #{relative}" unless File.realpath(path).start_with?(File.realpath(app) + '/')
    { 'path' => relative, 'size' => File.size(path), 'sha256' => Digest::SHA256.file(path).hexdigest }
  end

  def self.executable(app, relative, identifier)
    path = File.join(app, relative)
    raise "Bundled executable is missing or linked: #{relative}" unless File.executable?(path) && !File.symlink?(path)
    raise "Bundled executable must be arm64-only: #{relative}" unless capture('/usr/bin/lipo', '-archs', path).strip == 'arm64'
    capture('/usr/bin/codesign', '--verify', '--strict', '-R', "=identifier \"#{identifier}\"", path)
    artifact(app, relative).merge('architecture' => 'arm64', 'signing_identifier' => identifier)
  end

  # Call after verifying the outer signature, including nested code.
  def self.inspect_bundle(app, entitlements: self.entitlements(app))
    info = plist(File.join(app, 'Contents/Info.plist'))
    agent_directory = File.join(app, 'Contents/Library/LaunchAgents')
    agents = Dir.glob(File.join(agent_directory, 'com.kellyjanderson.readAloud*.fish.plist'))
    raise 'Expected exactly one bundled Fish agent descriptor' unless agents.one?
    identity = registration(info, entitlements, plist(agents.first))
    raise 'Bundled Fish agent descriptor has the wrong filename' unless File.basename(agents.first) == identity['plist']
    helpers = 'Contents/Helpers'
    fish_resources = 'Contents/Resources/fish-service'
    fish_library = "#{fish_resources}/mlx.metallib"
    require_metal_link(app, "#{helpers}/mlx.metallib", fish_library)
    workers = {
      'FishNative' => executable(app, "#{helpers}/FishNativeWorker", 'com.kellyjanderson.readAloud.FishNativeWorker')
        .merge('metal' => artifact(app, fish_library))
    }
    %w[QwenNative VoxtralNative MossNative].each do |name|
      nested = "#{helpers}/#{name}.app/Contents"
      next unless File.exist?(File.join(app, "#{helpers}/#{name}.app"))
      library = "#{nested}/Resources/mlx.metallib"
      require_metal_link(app, "#{nested}/MacOS/mlx.metallib", library)
      workers[name] = executable(app, "#{nested}/MacOS/#{name}Worker", "com.kellyjanderson.readAloud.#{name}Worker")
        .merge('metal' => artifact(app, library))
    end
    identity.merge('service' => executable(app, SERVICE_PATH, 'com.kellyjanderson.readAloud.FishService'), 'workers' => workers)
  end

  def self.require_metal_link(app, link, resource)
    path = File.join(app, link)
    raise "Invalid executable-relative Metal library: #{link}" unless File.symlink?(path) &&
      File.realpath(path) == File.realpath(File.join(app, resource))
  end
end
