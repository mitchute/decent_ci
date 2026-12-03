require 'tmpdir'
require_relative 'spec_helper'
require_relative '../lib/build'

RSpec.describe 'CI polling delay' do
  let(:compiler) { { :name => 'gcc' } }
  let(:candidate) do
    instance_double(PotentialBuild, :branch_name => 'feature', :compilers => [compiler], :next_build => nil,
                    :test_run= => nil, :needs_run => true, :descriptive_string => 'feature',
                    :this_src_dir => 'clone_branch', :needs_regression_test => false, :failure= => nil)
  end

  before do
    allow(Build).to receive(:new).and_return(instance_double(Build, :query_branches => nil, :query_pull_requests => nil,
                                                             :results_repositories => [], :potential_builds => [candidate],
                                                             :get_regression_base => nil))
  end

  def run_scan
    args = ARGV.dup
    token = ENV['GITHUB_TOKEN']
    logger = $logger
    ARGV.replace(%w[--delay-after-run=0 false dummy org/project])
    script = File.expand_path('../ci.rb', __dir__)
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        expect { load(script, true) }.to output.to_stdout
        File.read('decent_ci.log')
      ensure
        $logger.close unless $logger.equal?(logger)
      end
    end
  ensure
    $logger = logger
    ENV['GITHUB_TOKEN'] = token
    ARGV.replace(args)
  end

  it 'takes the idle delay when the results claim fails before execution' do
    expect(candidate).to receive(:post_results).with(compiler, true).and_raise(Octokit::Conflict)
    expect(candidate).not_to receive(:do_test)
    expect(run_scan).to include('No builds were run, sleeping for 0')
  end

  it 'counts a build that starts and then fails' do
    expect(candidate).to receive(:post_results).with(compiler, true).ordered
    expect(candidate).to receive(:do_test).with(compiler, nil).ordered.and_raise('build failed')
    expect(candidate).to receive(:post_results).with(compiler, false).ordered
    expect(run_scan).to include('Builds ran, starting the next scan without a delay')
  end
end
