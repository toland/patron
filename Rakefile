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

desc "Check the type signatures: sig/generated and rbi/generated up to date, RBS, Steep and Sorbet"
task :types do
  sh 'script/generate_types --check'
  sh 'rbs -I sig -r uri -r openssl -r pathname validate'
  sh 'steep check --severity-level=error'
  # srb adds the rbi/ of every gem in the bundle, and sord's own does not check
  sh({ 'SRB_SKIP_GEM_RBIS' => '1' }, 'srb tc')
end

desc "Fuzz the C form encoder with libFuzzer, ASan and UBSan. FUZZ_SECONDS=60; CLANG=clang, which " \
     "on macOS has to be Homebrew's ($(brew --prefix llvm)/bin/clang): Apple's ships no libFuzzer"
task :fuzz do
  clang = ENV.fetch("CLANG", "clang")
  curl_cflags = `curl-config --cflags`.strip
  curl_libs = `curl-config --libs`.strip
  mkdir_p "tmp/fuzz/corpus"
  sh "#{clang} -g -O1 -Wall -Wextra -Werror -fsanitize=fuzzer,address,undefined -fno-sanitize-recover=all " \
     "#{curl_cflags} fuzz/form_encode_fuzz.c #{curl_libs} -o tmp/fuzz/form_encode_fuzz"
  sh "tmp/fuzz/form_encode_fuzz -max_total_time=#{ENV.fetch('FUZZ_SECONDS', '60')} -max_len=4096 " \
     "-artifact_prefix=tmp/fuzz/ tmp/fuzz/corpus"
end

desc "Regenerate sig/generated and rbi/generated and commit them if they changed"
task "types:commit" do
  sh 'script/generate_types'
  unless `git status --porcelain -- sig/generated rbi/generated`.empty?
    sh 'git add sig/generated rbi/generated'
    sh "git commit -m 'Regenerate type signatures for #{Patron::VERSION}' -- sig/generated rbi/generated"
  end
end

# Before the build, so that the commit is in the tagged release and guard_clean finds the tree clean
Rake::Task[:release].prerequisites.unshift("types:commit")

task :default => [:clobber, :compile, :spec]
task :build => [:clobber] # Make sure no binaries end up in the gem
