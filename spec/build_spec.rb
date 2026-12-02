require 'octokit'
require 'rspec'

require_relative 'spec_helper'
require_relative '../lib/decent_exceptions'
require_relative '../lib/potentialbuild'
require_relative '../lib/build'

class DummyResponse2
  attr_accessor :rels

  def initialize
    @rels = {}
  end

  def headers
    {'a' => true}
  end
end

class DummyUser
  attr_reader :date
  def initialize(published_date)
    @date = published_date
  end
  def login
    true
  end
end

class DummyRelease
  def initialize(published_date, should_throw = false)
    @this_published_at = published_date
    @should_throw = should_throw
  end
  def author
    DummyUser.new(-1)
  end
  def published_at
    if @should_throw
      raise CannotMatchCompiler, 'hey'
    end
    @this_published_at
  end
  def tag_name
    'tag'
  end
  def url
    'http://dummy'
  end
  def assets
    ['stuff']
  end
end

class DummyCommit2
  attr_reader :author
  attr_reader :message
  def initialize(published_date, message)
    @message = message
    @author = DummyUser.new(published_date)
  end
end

class DummyCommit1
  attr_reader :commit
  attr_reader :author
  attr_reader :committer
  def initialize(published_date, use_committer_login, message)
    @commit = DummyCommit2.new(published_date, message)
    if use_committer_login
      @author = nil
      @committer = DummyUser.new(published_date)
    else
      @author = DummyUser.new(published_date)
      @committer = nil
    end
  end
  def sha
    'abc123'
  end
end

class DummyBranch
  attr_reader :name
  def initialize(published_date, name, commit_message, use_committer_login = false, should_throw = false)
    @name = name
    @published_date = published_date
    @use_committer_login = use_committer_login
    @should_throw = should_throw
    @commit_message = commit_message
  end
  def commit
    if @should_throw
      raise CannotMatchCompiler, "Again!"
    end
    DummyCommit1.new(@published_date, @use_committer_login, @commit_message)
  end
end

class DummyRepo
  attr_reader :full_name
  def initialize(repo_name)
    @full_name = repo_name
  end
end

class DummyPRHead
  attr_reader :full_name
  def initialize(repo_name, should_throw)
    @full_name = repo_name
    @should_throw = should_throw
  end
  def repo
    DummyRepo.new(@full_name)
  end
  def user
    DummyUser.new(-1)
  end
  def sha
    if @should_throw
      raise CannotMatchCompiler, 'World'
    end
    'abdc'
  end
  def ref
    '123'
  end
end

class DummyPR
  attr_reader :number
  attr_reader :assignee
  attr_reader :user
  attr_reader :updated_at
  attr_reader :head
  attr_reader :base
  def initialize(pr_number, external, bad_base = false, should_throw = false)
    @number = pr_number
    @assignee = nil
    @user = DummyUser.new(-1)
    @updated_at = 0
    if external
      @head = DummyPRHead.new('external', should_throw)
    else
      @head = DummyPRHead.new('origin', should_throw)
    end
    if bad_base
      @base = nil
    else
      @base = DummyPRHead.new('origin', should_throw)
    end
  end
end

class DummyContentResponse
  def content
    DummyCommit1.new(1, 2, "")
  end
end

class DummyClient2
  attr_accessor :content_response, :my_branches, :my_prs
  attr_reader :last_response

  def initialize
    @last_response = DummyResponse2.new
    t_base = Time.now
    t_base.utc
    t_too_old = t_base - 60*60*24*40
    t_recent = t_base - 60*60*24*2
    @my_releases = [
      DummyRelease.new(t_too_old),
      DummyRelease.new(t_recent),
      DummyRelease.new(-1),
      DummyRelease.new(t_recent, true)
    ]
    @my_branches = [
      DummyBranch.new(t_too_old, 'a', 'commit_message'),
      DummyBranch.new(t_recent, 'b', 'commit_message'),
      DummyBranch.new(-1, 'c', 'commit_message'),
      DummyBranch.new(t_recent, 'd', 'commit_message', true),
      DummyBranch.new(t_recent, 'e', 'commit_message', false, true),
      DummyBranch.new(t_recent, 'fixes-#191-dialog', 'commit_message'),
      DummyBranch.new(t_recent, 'g', "[decent_ci_skip]"),
      DummyBranch.new(t_recent, 'develop', "[decent_ci_skip]")
    ]
    @my_prs = [
      DummyPR.new(1, true, false),
      DummyPR.new(2, false, false),
      DummyPR.new(3, true, true),
      DummyPR.new(4, true, false, true)
    ]
    @content_response = DummyContentResponse.new
  end
  def user
    DummyUser.new(-1)
  end
  def releases(repo_name)
    @my_releases
  end
  def get(path, options)
    resource, page = path.split('?page=')
    rows = case File.basename(resource)
           when 'branches' then @my_branches
           when 'pulls' then @my_prs
           else raise "Unexpected request #{path}"
           end
    page = (page || 1).to_i
    @last_response.rels = {}
    if rows.size > page * 100
      @last_response.rels[:next] = OpenStruct.new(:href => "#{resource}?page=#{page + 1}")
    end
    rows.slice((page - 1) * 100, 100)
  end
  def branch(repo_name, branch_name)
    @my_branches.select { |b| b.name == branch_name }.first
  end
  def issue(repo_name, pr_number)
    @my_prs.select { |pr| pr.number == pr_number }.first
  end
  def create_contents(repo_name, file_path, commit_msg, document)
    @content_response
  end
end

class DummyConfiguration
  def regression_baseline_branch
    nil  # a different name here would allow a branch to target a different baseline
  end
  def regression_baseline_default
    'develop'
  end
  def repository
    'dummy'
  end
  def results_repository
    'dummy2'
  end
  def results_path
    'results_path'
  end
end

class DummyPotentialBuild
  attr_reader :branch_name
  attr_accessor :pr
  def initialize(branch_name)
    @branch_name = branch_name
  end
  def configuration
    DummyConfiguration.new
  end
  def pull_request?
    @pr
  end
end

describe 'Build Testing' do
  context 'when calling query_branches' do
    it 'should include branches that are valid and new' do
      allow(Octokit::Client).to receive(:new).and_return(DummyClient2.new)
      allow(PotentialBuild).to receive(:new).and_return(true)
      b = Build.new('abcdef', 'spec/resources', 10)
      expect(b.client.my_branches.length).to eql 8 # this is the absolute total
      b.query_branches
      expect(b.potential_builds.length).to eql 3 # this is the number of expected valid ones
    end

    it 'should include active branches beyond the first github page' do
      client = DummyClient2.new
      t_base = Time.now
      t_base.utc
      t_too_old = t_base - 60*60*24*40
      t_recent = t_base - 60*60*24*2
      client.my_branches = (1..100).map { |i| DummyBranch.new(t_too_old, "old-#{i}", 'commit_message') }
      client.my_branches << DummyBranch.new(t_recent, 'active-page-two-branch', 'commit_message')

      allow(Octokit::Client).to receive(:new).and_return(client)
      allow(PotentialBuild).to receive(:new).and_return(true)
      b = Build.new('abcdef', 'spec/resources', 10)
      b.query_branches
      expect(b.potential_builds.length).to eql 1
    end
  end
  context 'when calling query_pull_requests' do
    let(:client) { DummyClient2.new }
    let(:build) { Build.new('abcdef', 'org/origin', 10) }
    let(:settings) { { 'compilers' => [] } }
    let(:files) { { '.decent_ci.yaml' => YAML.dump(settings) } }

    before do
      allow(Octokit::Client).to receive(:new).and_return(client)
      allow_any_instance_of(PotentialBuild).to receive(:establish_os_characteristics).and_return([nil, 'Linux', 'test'])
      allow(client).to receive(:repo) { |name| double(:name => name) }
      allow(client).to receive(:content) do |_repo, options|
        if options[:path] == '.'
          files.keys.map { |name| double(:name => name) }
        else
          yaml = files.fetch(options[:path])
          raise IOError, 'Unavailable configuration' if yaml.nil?
          double(:content => Base64.strict_encode64(yaml))
        end
      end
    end

    it 'builds only valid external PRs and uses the default reminder for both internal and external PRs' do
      build.query_pull_requests
      expect(build.potential_builds.map(&:repository)).to eq(['external'])
      expect(build.pull_request_details.map { |d| d[:id] }).to eq([1, 2])
      expect(build.pull_request_details).to all(include(:aging_pull_requests_notification => true, :aging_pull_requests_numdays => 7))
    end

    it 'discovers external PRs and reminders beyond the first page exactly once' do
      client.my_prs = (1..101).map { |id| DummyPR.new(id, id == 101) }
      build.query_pull_requests
      expect(build.pull_request_details.map { |detail| detail[:id] }).to eq((1..101).to_a)
      expect(build.potential_builds.map(&:repository)).to eq(['external'])
    end

    it 'skips invalid thresholds per PR and accepts a quoted day count for the next PR' do
      build.query_pull_requests
      first, second = build.pull_request_details
      first[:aging_pull_requests_numdays] = 'not a number'
      second[:aging_pull_requests_numdays] = '28'
      second[:last_updated] = DateTime.now - 28
      expect(client).to receive(:add_comment).once.with('org/origin', 2, /28 days/)
      build.post_pull_request_reminders(false)
    end

    it 'skips disabled and too-recent reminders without contacting GitHub' do
      build.query_pull_requests
      first, second = build.pull_request_details
      first[:aging_pull_requests_notification] = false
      first[:aging_pull_requests_numdays] = 'invalid'
      second[:aging_pull_requests_numdays] = '28'
      second[:last_updated] = DateTime.now - 7
      expect($logger).not_to receive(:warn)
      expect($logger).not_to receive(:error)
      expect(client).not_to receive(:add_comment)
      build.post_pull_request_reminders(false)
    end

    context 'when the requested compiler is unavailable' do
      let(:settings) do
        {
          'compilers' => [{ 'name' => 'gcc', 'version' => '13.2' }],
          'notification_recipients' => ['maintainer'],
          'aging_pull_requests_numdays' => 28
        }
      end

      before do
        allow_any_instance_of(PotentialBuild).to receive(:setup_single_compiler).and_raise(CannotMatchCompiler)
      end

      it 'keeps the configured threshold and recipients' do
        build.query_pull_requests
        expect(build.potential_builds).to be_empty
        expect(build.pull_request_details.map { |d| d[:id] }).to eq([1, 2])
        expect(build.pull_request_details).to all(include(:aging_pull_requests_notification => true, :aging_pull_requests_numdays => 28,
                                                          :notification_users => include('maintainer')))
      end

      it 'honors an opt-out from the platform configuration' do
        files['.decent_ci-Linux.yaml'] = 'aging_pull_requests_notification: false'
        build.query_pull_requests
        expect(build.pull_request_details.map { |d| d[:id] }).to eq([1, 2])
        expect(build.pull_request_details).to all(include(:aging_pull_requests_notification => false))
      end
    end

    it 'skips reminders when a listed configuration file cannot be read' do
      files['.decent_ci-Linux.yaml'] = nil
      build.query_pull_requests
      expect(build.pull_request_details).to be_empty
    end

    it 'keeps the base threshold when a platform file has no overrides' do
      settings['aging_pull_requests_numdays'] = 28
      files['.decent_ci-Linux.yaml'] = '# No overrides'
      build.query_pull_requests
      expect(build.pull_request_details.map { |d| d[:aging_pull_requests_numdays] }).to eq([28, 28])
    end

    it 'skips reminders when the PR head has no configuration' do
      files.clear
      build.query_pull_requests
      expect(build.pull_request_details).to be_empty
    end
  end
  context 'when calling get_regression_base' do
    it 'should return valid regression base' do
      allow(Octokit::Client).to receive(:new).and_return(DummyClient2.new)
      b = Build.new('abc', 'spec/resources', 10)
      b.potential_builds = [DummyPotentialBuild.new('develop')]
      d = DummyPotentialBuild.new('branch')
      response = b.get_regression_base(d)
      expect(response).not_to be_nil
    end
    it 'should return nil if no valid regression base' do
      allow(Octokit::Client).to receive(:new).and_return(DummyClient2.new)
      b = Build.new('abc', 'spec/resources', 10)
      d = DummyPotentialBuild.new('branch')
      response = b.get_regression_base(d)
      expect(response).to be_nil
    end
  end
  context 'when calling needs_daily_task' do
    it 'should just do it' do
      allow(Octokit::Client).to receive(:new).and_return(DummyClient2.new)
      b = Build.new('abc', 'spec/resources', 10)
      expect(b.needs_daily_task('repo', 'results')).to be_truthy
    end
    it 'should fail gracefully when there is a problem' do
      d = DummyClient2.new
      d.content_response= nil
      allow(Octokit::Client).to receive(:new).and_return(d)
      b = Build.new('abc', 'spec/resources', 10)
      expect(b.needs_daily_task('repo', 'results')).to be_falsey
    end 
  end
  context 'when calling results_repositories' do
    it 'should get all potential build results repos' do
      d = DummyPotentialBuild.new('a')
      d.pr = true
      d2 = DummyPotentialBuild.new('b')
      d.pr = false
      d3 = DummyPotentialBuild.new('c')
      d.pr = true
      allow(Octokit::Client).to receive(:new).and_return(DummyClient2.new)
      b = Build.new('abc', 'spec/resources', 10)
      b.potential_builds = [d, d2, d3]
      expect(b.potential_builds.length).to eql 3
      expect(b.results_repositories.length).to eql 1 # two are valid, but they are duplicate, so only one results
    end
  end
end
