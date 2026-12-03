require 'rspec'
require_relative 'spec_helper'
require_relative '../lib/potentialbuild'
require_relative '../lib/resultsprocessor'

class PotentialBuildDummyRepo
  def name
    'repo_name'
  end
end

class PotentialBuildNamedDummy
  attr_reader :name
  def initialize(this_name)
    @name = this_name
  end
end

describe 'PotentialBuild Testing' do
  include ResultsProcessor
  context 'when doing simple construction' do
    it 'should succeed at construction' do
      allow_any_instance_of(Octokit::Client).to receive(:content).and_return([PotentialBuildNamedDummy.new('.decent_ci.yaml')])
      allow_any_instance_of(Octokit::Client).to receive(:repo).and_return(PotentialBuildDummyRepo.new)
      client = Octokit::Client.new(:access_token => 'abc')
      token = 'abc'
      repo = 'spec/resources'
      tag_name = ''
      commit_sha = 'abc123'
      branch_name = 'feature'
      author = 'octokat'
      release_url = nil
      release_assets = nil
      pull_id = 32
      pr_base_repo = nil
      pr_base_ref = nil
      PotentialBuild.new(client, token, repo, tag_name, commit_sha, branch_name, author, release_url, release_assets, pull_id, pr_base_repo, pr_base_ref)
    end
  end
  context 'when publishing build results' do
    let(:client) { Octokit::Client.new(:access_token => 'abc') }
    let(:build) { PotentialBuild.new(client, '', 'spec/resources', nil, 'abc', 'feature', 'author', nil, nil, nil, nil, nil) }
    let(:compiler) { build.compilers.first }

    before do
      allow(client).to receive(:content).and_return([PotentialBuildNamedDummy.new('.decent_ci.yaml')])
      allow(client).to receive(:repo).and_return(PotentialBuildDummyRepo.new)
      build.configuration.results_repository = 'org/results'
      build.configuration.results_path = '_posts'
      build.configuration.post_results_status = false
      build.configuration.post_results_comment = false
    end

    it 'verifies the pending and final documents without replaying either write' do
      path = nil
      pending_sha = nil
      expect(client).to receive(:create_contents).once do |repo, created_path, _message, document|
        path = created_path
        pending_sha = Open3.capture2('git', 'hash-object', '--stdin', :stdin_data => document).first.strip
        allow(client).to receive(:content).with(repo, hash_including(:path => path)).and_return(double(:sha => pending_sha))
        raise EOFError
      end
      build.post_results(compiler, true)
      expect(client).to receive(:update_contents).with('org/results', path, anything, pending_sha, anything).once do |repo, _, _, _, document|
        final_sha = Open3.capture2('git', 'hash-object', '--stdin', :stdin_data => document).first.strip
        allow(client).to receive(:content).with(repo, hash_including(:path => path)).and_return(double(:sha => final_sha))
        raise EOFError
      end
      build.post_results(compiler, false)
    end

    it 'rejects an otherwise identical pending document from a different run' do
      allow(SecureRandom).to receive(:uuid).and_return('this-run')
      expect(client).to receive(:create_contents).once do |repo, path, _message, document|
        expect(document).to include('this-run')
        other_document = document.gsub('this-run', 'other-run')
        other_sha = Open3.capture2('git', 'hash-object', '--stdin', :stdin_data => other_document).first.strip
        allow(client).to receive(:content).with(repo, hash_including(:path => path)).and_return(double(:sha => other_sha))
        raise EOFError
      end
      expect { build.post_results(compiler, true) }.to raise_error(EOFError)
      expect(client).not_to receive(:update_contents)
      expect { build.post_results(compiler, false) }.to raise_error(/no prior results document sha/)
    end

    context 'with commit statuses enabled' do
      before do
        build.configuration.post_results_status = true
        allow(client).to receive(:create_contents).and_return(double(:content => double(:sha => 'pending-sha')))
        allow(client).to receive(:update_contents).and_return(double(:content => double(:sha => 'final-sha')))
      end

      it 'keeps the claim and finalizes results after GitHub rejects the status' do
        expect(client).to receive(:create_status).with('spec/resources', 'abc', 'pending', anything).once.and_raise(Octokit::NotFound)
        expect(client).to receive(:create_status).with('spec/resources', 'abc', 'failure', anything).once.and_raise(Octokit::NotFound)
        build.post_results(compiler, true)
        build.post_results(compiler, false)
        expect(client).to have_received(:update_contents).with('org/results', anything, anything, 'pending-sha', anything).once
      end

      it 'retries only the final notification if a lost reply left the context pending' do
        allow(client).to receive(:create_status).with(anything, anything, 'pending', anything)
        build.post_results(compiler, true)
        expect(client).to receive(:create_status).with(anything, anything, 'failure', anything).ordered.and_raise(EOFError)
        status = double(:state => 'pending', :context => build.device_id(compiler))
        expect(build).to receive(:github_query_all_pages).with(client, 'spec/resources', 'commits/abc/statuses').ordered.and_return([status])
        expect(client).to receive(:create_status).with(anything, anything, 'failure', anything).ordered
        build.post_results(compiler, false)
        expect(client).to have_received(:update_contents).once
      end

      it 'does not duplicate an accepted final status after a lost reply' do
        allow(client).to receive(:create_status).with(anything, anything, 'pending', anything)
        build.post_results(compiler, true)
        expect(client).to receive(:create_status).with(anything, anything, 'failure', anything).once do |_, _, state, options|
          allow(build).to receive(:github_query_all_pages).and_return([OpenStruct.new(options.merge(:state => state))])
          raise EOFError
        end
        build.post_results(compiler, false)
        expect(client).to have_received(:update_contents).once
      end
    end
  end
  context 'when calling checkout' do
    let(:client) { Octokit::Client.new(:access_token => 'abc') }
    let(:pull_id) { nil }
    let(:base_repository) { nil }
    let(:tag) { nil }
    let(:revision) { @scheduled_sha }
    let(:build) { PotentialBuild.new(client, '', 'spec/resources', tag, revision, 'feature', 'author', nil, nil, pull_id, base_repository, nil) }

    def git(dir, *args)
      output, status = Open3.capture2e('git', '-C', dir, *args)
      raise output unless status.success?

      output.strip
    end

    around do |example|
      Dir.mktmpdir do |dir|
        @src = File.join(dir, 'source checkout')
        FileUtils.mkdir_p(@src)
        git(dir, 'init')
        git(dir, 'checkout', '-b', 'feature')
        %w[parent scheduled newer].each do |message|
          git(dir, '-c', 'user.name=CI', '-c', 'user.email=ci@example.org', '-c', 'commit.gpgsign=false', 'commit', '--allow-empty', '-m', message)
          @scheduled_sha = git(dir, 'rev-parse', 'HEAD') if message == 'scheduled'
        end
        git(dir, 'update-ref', 'refs/pull/1/head', 'HEAD')
        git(dir, 'tag', 'v1', @scheduled_sha)
        git(@src, 'init')
        git(@src, 'config', 'protocol.https.allow', 'never')
        git(@src, 'config', "url.file://#{dir}.insteadOf", "https://@github.com/#{base_repository || 'spec/resources'}")
        example.run
      end
    end

    before do
      allow(client).to receive(:content).and_return([PotentialBuildNamedDummy.new('.decent_ci.yaml')])
      allow(client).to receive(:repo).and_return(PotentialBuildDummyRepo.new)
    end

    shared_examples 'a shallow checkout of the scheduled commit' do
      it 'checks out the scheduled revision with one commit of history' do
        expect(build.checkout(@src)).to be(true)
        expect(git(@src, 'rev-parse', 'HEAD')).to eq(@scheduled_sha)
        expect(git(@src, 'rev-parse', '--is-shallow-repository')).to eq('true')
        expect(git(@src, 'rev-list', '--count', 'HEAD')).to eq('1')
      end
    end

    include_examples 'a shallow checkout of the scheduled commit'

    context 'when the pull request head has advanced' do
      let(:pull_id) { 1 }
      let(:base_repository) { 'upstream/project' }
      include_examples 'a shallow checkout of the scheduled commit'
    end

    context 'when a release supplies only its tag' do
      let(:tag) { 'v1' }
      let(:revision) { nil }
      include_examples 'a shallow checkout of the scheduled commit'
    end

    context 'when the scheduled commit is unavailable' do
      let(:revision) { 'a' * 40 }

      it 'fails the build before running CMake' do
        allow(build).to receive(:this_src_dir).and_return(@src)
        expect(build).not_to receive(:cmake_build)
        expect { build.do_test({}, nil) }.to raise_error(/Checkout failed/)
      end
    end
  end
  context 'when calling do_coverage' do
    before do
      allow_any_instance_of(Octokit::Client).to receive(:content).and_return([PotentialBuildNamedDummy.new('.decent_ci.yaml')])
      allow_any_instance_of(Octokit::Client).to receive(:repo).and_return(PotentialBuildDummyRepo.new)
      client = Octokit::Client.new(:access_token => 'abc')
      @p = PotentialBuild.new(client, '', 'spec/resources', '', '', '', '', '', '', 0, '', '')
    end
    it 'should quit gracefully if not doing coverage' do
      expect(@p.do_coverage({})).to be_nil
    end
    it 'should do coverage successfully' do
      allow_any_instance_of(Lcov).to receive(:lcov).and_return([1, 2, 3, 4])
      expect_any_instance_of(ResultsProcessor).to receive(:run_scripts).with(anything, instance_of(Array)).and_return(['out_url', 'stderr', 0])
      expect(@p.do_coverage({:coverage_enabled => true, :coverage_s3_bucket => 'bucket'})).to include 'out_url'
    end
  end
  context 'when calling do_upload' do
    before do
      allow_any_instance_of(Octokit::Client).to receive(:content).and_return([PotentialBuildNamedDummy.new('.decent_ci.yaml')])
      allow_any_instance_of(Octokit::Client).to receive(:repo).and_return(PotentialBuildDummyRepo.new)
      client = Octokit::Client.new(:access_token => 'abc')
      @p = PotentialBuild.new(client, '', 'spec/resources', '', '', '', '', '', '', 0, '', '')
    end
    it 'should quit gracefully if not doing upload' do
      expect(@p.do_upload({})).to be_nil
    end
    it 'should do upload successfully' do
      expect_any_instance_of(ResultsProcessor).to receive(:run_scripts).with(anything, instance_of(Array)).and_return(['out_url', 'stderr', 0])
      expect(@p.do_upload({:s3_upload => true, :coverage_s3_bucket => 'bucket'})).to include 'out_url'
    end
  end
  context 'when calling do_build' do
    before do
      allow_any_instance_of(Octokit::Client).to receive(:content).and_return([PotentialBuildNamedDummy.new('.decent_ci.yaml')])
      allow_any_instance_of(Octokit::Client).to receive(:repo).and_return(PotentialBuildDummyRepo.new)
      @client = Octokit::Client.new(:access_token => 'abc')
    end
    it 'should call cmake_build if it is trying to run any other compilers' do
      p = PotentialBuild.new(@client, '', 'spec/resources', '', '', '', '', '', '', 0, '', '')
      allow_any_instance_of(PotentialBuild).to receive(:checkout).and_return(true)
      expect_any_instance_of(PotentialBuild).to receive(:cmake_build).and_return(nil)
      p.do_build({:name => "OTHER"}, nil)
    end
  end
  context 'when calling do_test' do
    before do
      allow_any_instance_of(Octokit::Client).to receive(:content).and_return([PotentialBuildNamedDummy.new('.decent_ci.yaml')])
      allow_any_instance_of(Octokit::Client).to receive(:repo).and_return(PotentialBuildDummyRepo.new)
      @client = Octokit::Client.new(:access_token => 'abc')
    end
    it 'should build and run cmake tests when appropriate' do
      p = PotentialBuild.new(@client, '', 'spec/resources', '', '', '', '', '', '', 0, '', '')
      allow_any_instance_of(PotentialBuild).to receive(:do_build).and_return(true)
      expect_any_instance_of(PotentialBuild).to receive(:cmake_test).and_return(nil)
      p.do_test({:name => "gcccc"}, nil)
    end
    it 'should respond to ENV for skipping tests' do
      p = PotentialBuild.new(@client, '', 'spec/resources', '', '', '', '', '', '', 0, '', '')
      allow_any_instance_of(PotentialBuild).to receive(:do_build).and_return(true)
      ENV['DECENT_CI_SKIP_TEST'] = 'Y'
      p.do_test({:name => "gcccc"}, nil)  # should just return
      ENV.delete('DECENT_CI_SKIP_TEST')
    end
  end
  context 'when calling next_build' do
    it 'should reset attributes' do
      allow_any_instance_of(Octokit::Client).to receive(:content).and_return([PotentialBuildNamedDummy.new('.decent_ci.yaml')])
      allow_any_instance_of(Octokit::Client).to receive(:repo).and_return(PotentialBuildDummyRepo.new)
      client = Octokit::Client.new(:access_token => 'abc')
      p = PotentialBuild.new(client, '', 'spec/resources', '', '', '', '', '', '', 0, '', '')
      p.set_as_baseline
      expect(p.this_src_dir).to include 'baseline'
      p.next_build
      expect(p.failure).to be_falsey
      expect(p.this_src_dir).to include 'branch'
    end
  end
  context 'when calling needs_regression_test' do
    it 'should skip it for several flags' do
      allow_any_instance_of(Octokit::Client).to receive(:content).and_return([PotentialBuildNamedDummy.new('.decent_ci.yaml')])
      allow_any_instance_of(Octokit::Client).to receive(:repo).and_return(PotentialBuildDummyRepo.new)
      client = Octokit::Client.new(:access_token => 'abc')
      p = PotentialBuild.new(client, '', 'spec/resources', '', '', '', '', '', '', 0, '', '')
      expect(p.needs_regression_test({:skip_regression => false})).to be_truthy
      expect(p.needs_regression_test({:skip_regression => true})).to be_falsey
      ENV['DECENT_CI_SKIP_REGRESSIONS'] = 'Y'
      expect(p.needs_regression_test({:skip_regression => false})).to be_falsey
      ENV.delete('DECENT_CI_SKIP_REGRESSIONS')
    end
    it 'should run it when things are just right' do
      allow_any_instance_of(Octokit::Client).to receive(:content).and_return([PotentialBuildNamedDummy.new('.decent_ci.yaml')])
      allow_any_instance_of(Octokit::Client).to receive(:repo).and_return(PotentialBuildDummyRepo.new)
      client = Octokit::Client.new(:access_token => 'abc')
      p = PotentialBuild.new(client, '', 'spec/resources', '', '', '', '', '', '', 0, '', '')
      expect(p.needs_regression_test({:skip_regression => false})).to be_truthy
    end
  end
  context 'when calling parse_callgrind' do
    before do
      allow_any_instance_of(Octokit::Client).to receive(:content).and_return([PotentialBuildNamedDummy.new('.decent_ci.yaml')])
      allow_any_instance_of(Octokit::Client).to receive(:repo).and_return(PotentialBuildDummyRepo.new)
      client = Octokit::Client.new(:access_token => 'abc')
      @p = PotentialBuild.new(client, '', 'spec/resources', '', '', '', '', '', '', 0, '', '')
    end
    it 'should properly parse a callgrind file' do
      dir = Dir.mktmpdir
      callgrind_file = File.join(dir, 'callgrind.out')
      output_content = <<-GRIND
# callgrind format
events: Instructions

fl=file1.c
fn=main
16 20
cfn=func1
calls=1 50
16 400
cfi=file2.c
cfn=func2
calls=3 20
16 400

fn=func1
51 100
cfi=file2.c
cfn=func2
calls=2 20
51 300

fl=file2.c
fn=func2
20 700
      GRIND
      open(callgrind_file, 'w') { |f| f << output_content }
      response = @p.parse_callgrind(dir, callgrind_file)
      expect(response['data'].length).to eql 2
    end
  end
  context 'when calling needs_run' do
    before do
      allow_any_instance_of(Octokit::Client).to receive(:content).and_return([PotentialBuildNamedDummy.new('.decent_ci.yaml')])
      allow_any_instance_of(Octokit::Client).to receive(:repo).and_return(PotentialBuildDummyRepo.new)
      client = Octokit::Client.new(:access_token => 'abc')
      @p = PotentialBuild.new(client, '', 'spec/resources', '', '', '', '', '', '', 0, '', '')
    end
    it 'should always need to run for test runs' do
      @p.test_run = true
      expect(@p.needs_run({})).to be_truthy
    end
    it 'should need to run if no matching files are found' do
      allow_any_instance_of(Octokit::Client).to receive(:content).and_return([PotentialBuildNamedDummy.new('a'), PotentialBuildNamedDummy.new('b')])
      expect(@p.needs_run({})).to be_truthy
    end
    it 'should not need to run if a matching file is found' do
      anticipated_name = @p.results_file_name({})
      allow_any_instance_of(Octokit::Client).to receive(:content).and_return([PotentialBuildNamedDummy.new(anticipated_name)])
      expect(@p.needs_run({})).to be_falsey
    end
  end
  context 'when calling this_branch_folder' do
    before do
      allow_any_instance_of(Octokit::Client).to receive(:content).and_return([PotentialBuildNamedDummy.new('.decent_ci.yaml')])
      allow_any_instance_of(Octokit::Client).to receive(:repo).and_return(PotentialBuildDummyRepo.new)
      @client = Octokit::Client.new(:access_token => 'abc')
    end
    it 'should use the tag name for tagged builds' do
      p = PotentialBuild.new(@client, '', 'spec/resources', 'ABCDEF', '', 'branch', '', '', '', 0, '', '')
      expect(p.this_branch_folder).to include 'ABCDEF'
    end
    it 'should use the branch name for non-tagged builds' do
      p = PotentialBuild.new(@client, '', 'spec/resources', '', '', 'branch', '', '', '', 0, '', '')
      expect(p.this_branch_folder).to include 'branch'
    end
  end
  context 'when calling small attribute functions' do
    before do
      allow_any_instance_of(Octokit::Client).to receive(:content).and_return([PotentialBuildNamedDummy.new('.decent_ci.yaml')])
      allow_any_instance_of(Octokit::Client).to receive(:repo).and_return(PotentialBuildDummyRepo.new)
      client = Octokit::Client.new(:access_token => 'abc')
      @p = PotentialBuild.new(client, '', 'spec/resources', '', '', '', '', '', '', 0, '', '')
    end
    it 'get_src_dir should make a selection based on baseline mode' do
      expect(@p.this_src_dir).to include 'branch'
      @p.set_as_baseline
      expect(@p.this_src_dir).to include 'baseline'
    end
    it 'this_regression_dir just return a clone-regression dir name' do
      expect(@p.this_regression_dir).to include 'regression'
    end
    it 'device_tag should return a string with optional debug tag' do
      expect(@p.device_tag({:build_tag => 'hello', :build_type => 'Release'})).not_to include 'Release'
      expect(@p.device_tag({:build_tag => 'hello', :build_type => 'Debug'})).to include 'Debug'
      expect(@p.device_tag({:build_tag => 'hello', :build_type => 'RelWithDebInfo'})).to include 'RelWithDebInfo'
    end
    it 'device_tag should return a string with optional debug tag' do
      expect(@p.device_tag({:build_tag => 'hello', :build_type => 'Release'})).not_to include 'Release'
      expect(@p.device_tag({:build_tag => 'hello', :build_type => 'Debug'})).to include 'Debug'
      expect(@p.device_tag({:build_tag => 'hello', :build_type => 'RelWithDebInfo'})).to include 'RelWithDebInfo'
    end
    it 'descriptive_string should just return a string' do
      expect(@p.descriptive_string).to be_instance_of String
    end
    it 'device_id should just return a string' do
      expect(@p.device_id({})).to be_instance_of String
    end
    it 'build_base_name should just return a string' do
      expect(@p.build_base_name({})).to be_instance_of String
    end
    it 'results_file_name should just return a string' do
      expect(@p.results_file_name({})).to be_instance_of String
    end
    it 'short_build_base_name should just return a string' do
      expect(@p.short_build_base_name({})).to be_instance_of String
    end
    it 'boolean flag functions should return booleans' do
      expect(@p.release?).to be_in([true, false])
      expect(@p.pull_request?).to be_in([true, false])
    end
    it 'compilers should just get compilers from configuration' do
      @p.configuration.compilers = 'hello'
      expect(@p.compilers).to eql 'hello'
    end
  end
end
