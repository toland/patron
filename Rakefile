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

desc "Check the type signatures: sig/generated up to date, RBS, Steep and Sorbet"
task :types do
  sh 'script/generate_rbs --check'
  sh 'rbs -I sig -r uri -r openssl -r pathname validate'
  sh 'steep check --severity-level=error'
  sh 'srb tc'
end

desc "Regenerate sig/generated and commit it if it changed"
task "types:commit" do
  sh 'script/generate_rbs'
  unless `git status --porcelain -- sig/generated`.empty?
    sh 'git add sig/generated'
    sh "git commit -m 'Regenerate type signatures for #{Patron::VERSION}' -- sig/generated"
  end
end

# Before the build, so that the commit is in the tagged release and guard_clean finds the tree clean
Rake::Task[:release].prerequisites.unshift("types:commit")

task :default => [:clobber, :compile, :spec]
task :build => [:clobber] # Make sure no binaries end up in the gem
