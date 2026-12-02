require 'base64'
require 'rspec'

require_relative 'spec_helper'
require_relative '../lib/github'
require_relative '../cleanup'

class CleanupDummyItem
  attr_reader :name, :path, :sha, :type

  def initialize(type, path, sha = 'sha')
    @type = type
    @path = path
    @name = File.basename(path)
    @sha = sha
  end
end

class CleanupDummyBlob
  attr_reader :content

  def initialize(content)
    @content = Base64.encode64(content)
  end
end

class CleanupDummyBranch
  attr_reader :name

  def initialize(name)
    @name = name
  end
end

class CleanupDummyClient
  attr_reader :deleted_files, :branch_pages, :last_response

  def initialize(result_branch_name)
    @result_file = CleanupDummyItem.new('file', '_posts/UCRM/result.html', 'result-sha')
    @result_branch_name = result_branch_name
    @deleted_files = []
    @branch_pages = []
  end

  def contents(_repository, options)
    return [@result_file] if options[:path] == '_posts'

    []
  end

  def blob(_repository, _sha)
    CleanupDummyBlob.new(
      {
        'title' => 'EnergyPlus result',
        'date' => DateTime.now.strftime('%F %T'),
        'pending' => false,
        'branch_name' => @result_branch_name,
        'pull_request_issue_id' => '',
        'device_id' => 'linux-gcc',
        'commit_sha' => 'abc123'
      }.to_yaml
    )
  end

  def get(path, options)
    @last_response = OpenStruct.new(:rels => {})
    case File.basename(path)
    when 'branches'
      @branch_pages << 1
      @last_response.rels[:next] = OpenStruct.new(:href => "#{path}?page=2")
      (1..options[:per_page]).map { |i| CleanupDummyBranch.new("old-branch-#{i}") }
    when 'branches?page=2'
      @branch_pages << 2
      [CleanupDummyBranch.new(@result_branch_name)]
    when 'releases', 'pulls'
      []
    else
      raise "Unexpected request #{path}"
    end
  end

  def delete_contents(_repository, path, _message, _sha)
    @deleted_files << path
  end
end

describe 'Cleanup Testing' do
  context 'when calling clean_up' do
    let(:client) { CleanupDummyClient.new('update-csv-rvi-mvi') }
    let(:limits) do
      {
        'history_total_file_limit' => 5000,
        'history_long_running_branch_names' => ['develop', 'master'],
        'history_feature_branch_file_limit' => 5,
        'history_long_running_branch_file_limit' => 20
      }
    end

    it 'does not delete branch results when the branch appears after the first GitHub page' do
      clean_up(client, 'NatLabRockies/EnergyPlus', 'Myoldmopar/EnergyPlusBuildResults', '_posts', 30, limits)

      expect(client.branch_pages).to eql [1, 2]
      expect(client.deleted_files).to be_empty
    end

    it 'aborts cleanup before any deletion if a later listing page is missing' do
      allow(client).to receive(:get).and_call_original
      allow(client).to receive(:get).with('repos/NatLabRockies/EnergyPlus/branches?page=2', {}).and_return(nil)

      expect {
        clean_up(client, 'NatLabRockies/EnergyPlus', 'Myoldmopar/EnergyPlusBuildResults', '_posts', 30, limits)
      }.to raise_error(RuntimeError, /Expected a GitHub results page/)
      expect(client.deleted_files).to be_empty
    end
  end
end
