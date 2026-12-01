#!/usr/bin/env ruby
# Preserve the license files from the exact linked SwiftPM checkouts and their
# vendored libraries. Keep upstream paths so contributors and terms stay paired.
require 'fileutils'
require 'open3'
require 'pathname'

package = Pathname(ARGV.fetch(0)).expand_path
output = package.join('.build/release', ARGV.fetch(1, 'FishNativeNotices'))
FileUtils.mkdir_p(output)
FileUtils.cp(package.join('LICENSE'), output.join(ARGV.fetch(2, 'speech-swift-LICENSE')))
FileUtils.cp(package.join('Package.resolved'), output)
package.join('.build/checkouts').children.sort.each do |repo|
  list, status = Open3.capture2('git', '-C', repo.to_s, 'ls-files', '-z')
  abort "Cannot inventory #{repo.basename}" unless status.success?
  list.split("\0").each do |relative|
    next unless File.basename(relative).match?(/\A(?:LICEN[SC]ES?|COPYING|NOTICE|ACKNOWLEDGMENTS)(?:\z|[._-])/i)
    file = repo.join(relative)
    next unless file.file? && !file.symlink?
    target = output.join(repo.basename, relative)
    FileUtils.mkdir_p(target.dirname)
    FileUtils.install(file, target, mode: 0o644)
  end
end
