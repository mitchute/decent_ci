# frozen_string_literal: true

require 'net/http'
require 'socket'

TRANSIENT_GITHUB_ERRORS = [
  EOFError,
  IOError,
  Errno::ECONNRESET,
  Errno::ECONNREFUSED,
  Errno::ETIMEDOUT,
  Net::OpenTimeout,
  Net::ReadTimeout,
  SocketError
].freeze

def transient_github_error?(error)
  return true if TRANSIENT_GITHUB_ERRORS.any? { |klass| error.is_a?(klass) }

  return true if defined?(Faraday::ConnectionFailed) && error.is_a?(Faraday::ConnectionFailed)
  return true if defined?(Faraday::TimeoutError) && error.is_a?(Faraday::TimeoutError)

  false
end

def github_client(token)
  middleware = Octokit.middleware.dup
  # Octokit's optional HTTP retry middleware also replays PUT and DELETE by default.
  retry_handler = if defined?(Faraday::Request::Retry)
                    Faraday::Request::Retry
                  elsif defined?(Faraday::Retry::Middleware)
                    Faraday::Retry::Middleware
                  end
  if retry_handler && middleware.handlers.include?(retry_handler)
    exceptions = retry_handler::DEFAULT_EXCEPTIONS + [Octokit::ServerError]
    middleware.swap(retry_handler, retry_handler, methods: %i[get head options], exceptions: exceptions)
  end
  Octokit::Client.new(:access_token => token, :middleware => middleware)
end

def github_check_rate_limit(headers)
  rate_limit = headers['x-ratelimit-limit'].to_i
  rate_limit_remaining = headers['x-ratelimit-remaining'].to_i
  rate_limit_reset = headers['x-ratelimit-reset'].to_i
  rate_limit_start = rate_limit_reset - 60 * 60 # 60 minutes in seconds

  t = Time.now
  t.utc
  rate_limit_current_time = t.to_i

  burn_rate_queries_per_second = (rate_limit - rate_limit_remaining).to_f / (rate_limit_current_time - rate_limit_start).to_f
  burn_rate_queries_per_hour = burn_rate_queries_per_second * 60 * 60

  $logger.info("ratelimit #{rate_limit}")
  $logger.info("ratelimit_remaining #{rate_limit_remaining}")
  $logger.info("ratelimit_reset #{rate_limit_reset}")
  $logger.info("ratelimit_start #{rate_limit_start}")
  $logger.info("ratelimit_current_time #{rate_limit_current_time}")
  $logger.info("ratelimit_burn_rate_queries_per_hour #{burn_rate_queries_per_hour}")

  rate_limit_reset - rate_limit_current_time # return seconds until next reset
end

def github_query_all_pages(client, repository, resource, options = {})
  path = "#{Octokit::Repository.path(repository)}/#{resource}"
  params = options.merge(:per_page => 100)
  items = []

  # A single GET leaves pagination to this loop even when Octokit auto-pagination is enabled.
  loop do
    page = github_query(client) { client.get(path, params) }
    raise "Expected a GitHub results page for #{path}" unless page.is_a?(Array)

    items.concat(page)
    next_page = client.last_response.rels[:next]
    return items unless next_page

    path = next_page.href
    params = {}
  end
end

def github_write(client, &operation)
  # A transport failure can arrive after GitHub has already committed a write.
  github_query(client, retry_transport: false, &operation)
end

def github_query(client, num_retries = 2, retry_transport: true)
  count = 0
  loop do
    begin
      return yield
    rescue Octokit::TooManyRequests => e
      count += 1

      if count > num_retries
        $logger.error('Rate limit has been exceeded retries exhausted, re-throwing error')
        raise
      end

      headers = nil

      if e.respond_to?(:response_headers)
        begin
          headers = e.response_headers
        rescue NoMethodError
          headers = nil
        end
      end

      headers ||= e.response.headers if e.respond_to?(:response) && !e.response.nil? && e.response.respond_to?(:headers)
      headers ||= client.last_response.headers if !client.nil? && client.respond_to?(:last_response) && !client.last_response.nil? && client.last_response.respond_to?(:headers)

      unless headers
        $logger.error('Rate limit has been exceeded but response headers are unavailable, re-throwing original error')
        raise
      end

      time_to_sleep = github_check_rate_limit(headers) + 3 # add a little buffer to the delay time
      $logger.info("Rate limit has been exceeded, rate limit will be reset in: #{time_to_sleep}s")
      $logger.info("Rate limit has been exceeded, sleeping for: #{time_to_sleep}s")

      sleep(time_to_sleep) if time_to_sleep.positive?
    rescue => e
      raise unless retry_transport && transient_github_error?(e)

      count += 1

      if count > num_retries
        $logger.error("Transient GitHub error retries exhausted, re-throwing error: #{e.class}: #{e}")
        raise
      end

      time_to_sleep = count**2
      $logger.warn("Transient GitHub error #{e.class}: #{e}. Sleeping for #{time_to_sleep}s before retry #{count} of #{num_retries}")
      sleep(time_to_sleep)
    end
  end
end
