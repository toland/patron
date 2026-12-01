# frozen_string_literal: true

require 'rake/clean'
require 'rake/extensiontask'
require 'rspec/core/rake_task'
require "bundler/gem_tasks"
require 'yard'

RSpec::Core::RakeTask.new(:spec)

Rake::ExtensionTask.new do |ext|
  ext.name = 'session_ext'           # indicate the name of the extension.
  ext.ext_dir = 'ext/patron'         # search for 'hello_world' inside it.
  ext.lib_dir = 'lib/patron'         # put binaries into this folder.
end

CLEAN.include FileList["ext/patron/*"].exclude(/^.*\.(rb|c|h)$/)
CLOBBER.include %w( doc coverage pkg )

desc "Start an IRB shell"
task :shell => :compile do
  sh 'irb -I./lib -r patron'
end

desc "Generate YARD documentation"
YARD::Rake::YardocTask.new do |t|
  t.files   = ['lib/**/*.rb', 'ext/**/*.c' ]
  t.options = ['--markup markdown']
  t.stats_options = ['--list-undoc']
end

task :default => [:clobber, :compile, :spec]
task :build => [:clobber] # Make sure no binaries end up in the gem

namespace :faraday do
  desc "Run Faraday's own integration specs against the Patron adapter (needs httpbin and proxies, see spec/faraday_integration)"
  task :integration => :compile do
    version = Gem.loaded_specs.fetch("faraday").version.to_s
    checkout = "tmp/faraday-#{version}"
    # Only spec/integration is checked out: everything else these specs use comes from the gem
    unless File.directory?("#{checkout}/spec/integration")
      rm_rf checkout
      sh "git", "clone", "--quiet", "--depth", "1", "--branch", "v#{version}", "--filter=blob:none",
         "--no-checkout", "https://github.com/lostisland/faraday.git", checkout
      sh "git", "-C", checkout, "sparse-checkout", "set", "--no-cone", "/spec/integration/"
      sh "git", "-C", checkout, "checkout", "--quiet"
    end
    sh "rspec", "--options", "spec/faraday_integration/.rspec", "#{checkout}/spec/integration"
  end
end
