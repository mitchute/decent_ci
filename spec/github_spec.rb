require 'octokit'
require 'rspec'
require_relative 'spec_helper'
require_relative '../lib/github'

class DummyResponse
  def headers
    t = Time.now + 5 # 5 seconds in the future
    t.utc
    rate_limit_reset_time = t.to_i
    {
        'x-ratelimit-limit' => '5000',
        'x-ratelimit-remaining' => '4999',
        'x-ratelimit-reset' => rate_limit_reset_time
    }
  end
end

class DummyClient
  def last_response
    DummyResponse.new
  end
end

class NilResponseClient
  def last_response
    nil
  end
end

def dummy_function
  raise Octokit::TooManyRequests
end

def eof_function
  raise EOFError, 'end of file reached'
end

describe 'GitHub Testing' do
  it 'follows each next link once even when Octokit auto-pagination is enabled' do
    pages = []
    first = '/repos/org/repo/pulls?state=open&per_page=100'
    following = "#{first}&page=2"
    stubs = Faraday::Adapter::Test::Stubs.new do |stub|
      stub.get(first) do
        pages << 1
        [200, { 'Content-Type' => 'application/json', 'Link' => %(<https://api.github.com#{following}>; rel="next") }, '[1]']
      end
      stub.get(following) do
        pages << 2
        [200, { 'Content-Type' => 'application/json' }, '[2]']
      end
    end
    middleware = Faraday::RackBuilder.new { |builder| builder.adapter :test, stubs }
    client = Octokit::Client.new(:auto_paginate => true, :middleware => middleware)
    expect(github_query_all_pages(client, 'org/repo', 'pulls', :state => 'open')).to eq([1, 2])
    expect(pages).to eq([1, 2])
  end

  it 'does not replay a write if the reply is lost' do
    attempts = 0
    stubs = Faraday::Adapter::Test::Stubs.new do |stub|
      stub.put('/repos/org/repo/contents/result') do
        attempts += 1
        raise Faraday::TimeoutError, 'reply lost'
      end
    end
    client = github_client('test')
    client.middleware.adapter :test, stubs
    expect {
      github_write(client) { client.create_contents('org/repo', 'result', 'build result', 'pending') }
    }.to raise_error(Faraday::TimeoutError)
    expect(attempts).to eq(1)
  end

  context 'when calling github_query' do
    it 'should yield whatever pass in for quick results' do
      quick_response = github_query(nil) { 3.14 }
      expect(quick_response).to eql 3.14
    end
    it 'should eventually fail if rate limit persists' do
      c = DummyClient.new
      expect{ github_query(c, 1) { dummy_function } }.to raise_error Octokit::TooManyRequests
    end
    it 'should re-raise the original rate limit error when headers are unavailable' do
      c = NilResponseClient.new
      allow(Kernel).to receive(:sleep)
      expect { github_query(c, 1) { dummy_function } }.to raise_error Octokit::TooManyRequests
    end
    it 'should retry transient transport failures and eventually succeed' do
      allow(Kernel).to receive(:sleep)
      attempts = 0
      response = github_query(nil, 2) do
        attempts += 1
        raise EOFError, 'end of file reached' if attempts == 1

        :ok
      end

      expect(response).to eql :ok
      expect(attempts).to eql 2
    end
    it 'should eventually fail if transient transport failures persist' do
      allow(Kernel).to receive(:sleep)
      expect { github_query(nil, 1) { eof_function } }.to raise_error EOFError
    end
  end
  context 'when calling github_check_rate_limit' do
    it 'should calculate proper rate limits' do
      t = Time.now + 3600 # 1 hour in the future
      t.utc
      rate_limit_reset_time = t.to_i
      rate_limit_hash = {
        'x-ratelimit-limit' => '5000',
        'x-ratelimit-remaining' => '4999',
        'x-ratelimit-reset' => rate_limit_reset_time
      }
      response = github_check_rate_limit(rate_limit_hash)
      expect(response).to be_between(3500, 3600)
    end
  end
end
