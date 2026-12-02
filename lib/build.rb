# frozen_string_literal: true

require 'octokit'
require 'json'
require 'open3'
require 'pathname'
require 'active_support/core_ext/hash'
require 'find'
require 'logger'
require 'fileutils'
require 'ostruct'
require 'yaml'
require 'base64'

require_relative 'codemessage'
require_relative 'decent_exceptions'
require_relative 'testresult'
require_relative 'potentialbuild'
require_relative 'github'

# Top level class that loads the list of potential builds from github
class Build
  attr_reader :client, :pull_request_details
  attr_accessor :potential_builds

  def initialize(token, repository, max_age)
    @client = github_client(token)
    @token = token
    @repository = repository
    @user = github_query(@client) { @client.user }
    github_query(@client) { @user.login }
    @potential_builds = []
    @max_age = max_age
    github_check_rate_limit(@client.last_response.headers)
  end

  def query_branches
    branches = github_query_all_pages(@client, @repository, 'branches')

    branches.each do |b|
      if b.name.include?('#')
        $logger.warn("Skipping branch that starts with hash symbol: #{b.name}")
        next
      end
      $logger.debug("Querying potential build: #{b.name}")
      branch_details = github_query(@client) { @client.branch(@repository, b.name) }
      skip_message_present = false
      begin
        skip_message_present = branch_details.commit.commit.message['[decent_ci_skip]']
      rescue
        # Ignored
      end
      next if skip_message_present && branch_details.name != 'develop' # only skip if we have the msg on a non-develop branch

      begin
        days = (DateTime.now - DateTime.parse(branch_details.commit.commit.author.date.to_s)).round
        if days <= @max_age
          login = 'Unknown'
          if branch_details.commit.author.nil?
            $logger.debug('Commit author is nil, getting login details from committer information')
            login = branch_details.commit.committer.login unless branch_details.commit.committer.nil?

            $logger.debug("Login set to #{login}")
          else
            login = branch_details.commit.author.login
          end

          @potential_builds << PotentialBuild.new(@client, @token, @repository, nil, b.commit.sha, b.name, login, nil, nil, nil, nil, nil)
          $logger.info("Found a branch to add to potential_builds: #{b.name}")
        else
          $logger.info("Skipping potential build (#{b.name}), it hasn't been updated in #{days} days")
        end
      rescue DecentCIKnownError => e
        $logger.info("Skipping potential branch (#{b.name}): #{e}")
      rescue => e
        $logger.info("Skipping potential branch (#{b.name}): #{e} #{e.backtrace}")
      end
    end
  end

  # note, only builds 'external' pull_requests. Internal ones would have already
  # been built as a branch
  def query_pull_requests
    # This line is where we want to add :accept => 'application/vnd.github.shadow-cat-preview+json' for draft PRs
    pull_requests = github_query_all_pages(@client, @repository, 'pulls', :state => 'open')

    @pull_request_details = []

    pull_requests.each do |p|
      if p.head.repo.nil?
        $logger.info("Skipping potential PR (#{p.number}): Forked repo is null (deleted?)")
        next
      end

      issue = github_query(@client) { @client.issue(@repository, p.number) }
      $logger.debug("Issue loaded: #{issue}")
      begin
        pb = PotentialBuild.new(@client, @token, p.head.repo.full_name, nil, p.head.sha, p.head.ref, p.head.user.login, nil, nil, p.number, p.base.repo.full_name, p.base.ref) do |config|
          @pull_request_details << pull_request_detail(p, issue, config)
        end

        if p.head.repo.full_name == p.base.repo.full_name
          $logger.info("Skipping pull-request originating from head repo: #{p.number}")
        else
          $logger.info("Found an external PR to add to potential_builds: #{p.number}")
          @potential_builds << pb
        end
      rescue DecentCIKnownError => e
        $logger.info("Skipping potential PR (#{p.number}): #{e}")
      rescue => e
        $logger.info("Skipping potential PR (#{p.number}): #{e} #{e.backtrace}")
      end
    end
  end

  def post_pull_request_reminders(test_mode)
    @pull_request_details.each { |detail| post_pull_request_reminder(detail, test_mode) }
  end

  def get_regression_base(t_potential_build)
    config = t_potential_build.configuration
    defined_baseline = config.send("regression_baseline_#{t_potential_build.branch_name}")

    default_baseline = config.regression_baseline_default
    default_baseline = 'develop' if default_baseline.nil? && t_potential_build.branch_name != 'develop' && t_potential_build.branch_name != 'master'

    baseline = defined_baseline || default_baseline

    $logger.info("Baseline defined as: '#{baseline}' for branch '#{t_potential_build.branch_name}'")

    baseline = nil if [t_potential_build.branch_name, ''].include? baseline

    $logger.info("Baseline refined to: '#{baseline}' for branch '#{t_potential_build.branch_name}'")

    return nil if baseline.nil? || baseline == ''

    @potential_builds.each do |p|
      # TODO: Protect other fork develop branches from inadvertently becoming the baseline branch
      return p if p.branch_name == baseline
    end

    nil
  end

  def needs_daily_task(results_repo, results_path)
    dateprefix = DateTime.now.utc.strftime('%F')
    document =
      <<-HEADER
---
title: #{dateprefix} Daily Task
tags: daily_task
date: #{DateTime.now.utc.strftime('%F %T')}
repository: #{@repository}
machine_name: #{Socket.gethostname}
machine_ip: #{Socket.ip_address_list.find { |ai| ai.ipv4? && !ai.ipv4_loopback? }.ip_address}
---

      HEADER

    response = github_write(@client) do
      @client.create_contents(
        results_repo,
        "#{results_path}/#{dateprefix}-DailyTaskRun",
        "Commit daily task run file: #{dateprefix}-DailyTaskRun",
        document
      )
    end

    $logger.info("Daily task document sha: #{response.content.sha}")
    true
  rescue
    $logger.info('Daily task file not created, skipping daily task')
    false
  end

  def results_repositories
    s = Set.new
    @potential_builds.each do |p|
      s << [p.configuration.repository, p.configuration.results_repository, p.configuration.results_path] unless p.pull_request?
    end
    s
  end

  private

  def post_pull_request_reminder(detail, test_mode)
    return unless detail[:aging_pull_requests_notification].to_s.strip.casecmp('true').zero?

    threshold = detail[:aging_pull_requests_numdays].to_s.strip
    unless /\A[0-9]+\z/.match?(threshold)
      $logger.warn("Skipping reminder for PR ##{detail[:id]}: invalid aging_pull_requests_numdays #{threshold.inspect}")
      return
    end

    days = (DateTime.now - DateTime.parse(detail[:last_updated].to_s)).round
    return if days < threshold.to_i

    mentions = detail[:notification_users].map { |user| "@#{user}" }
    message = (mentions << "it has been #{days} days since this pull request was last updated.").join(' ')
    $logger.info("Reminder for PR ##{detail[:id]}: #{message}")
    github_write(@client) { @client.add_comment(detail[:repo], detail[:id], message) } unless test_mode
  rescue => e
    $logger.error("Unable to post reminder for PR ##{detail[:id]}: #{e}")
  end

  def pull_request_detail(pull_request, issue, config)
    owner = issue.assignee&.login
    creator = pull_request.user.login
    notification_users = Set.new([owner, creator].compact)
    notification_users.merge(config.notification_recipients) if config.notification_recipients

    {
      :id => pull_request.number,
      :creator => creator,
      :owner => owner,
      :last_updated => issue.updated_at,
      :repo => @repository,
      :notification_users => notification_users,
      :aging_pull_requests_notification => config.aging_pull_requests_notification,
      :aging_pull_requests_numdays => config.aging_pull_requests_numdays
    }
  end
end
