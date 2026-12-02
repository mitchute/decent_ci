require 'coveralls'
require 'logger'
require 'simplecov'
require 'simplecov-console'
require 'simplecov-lcov'

unless ENV['SIMPLECOV_DISABLE'] == '1'
  require 'coverage'
  # load up the coverage stuff so the shims are in place for loading actual source afterwards
  SimpleCov.add_filter "lib/processor.rb"
  Coveralls.wear! unless Coverage.respond_to?(:running?) && Coverage.running?
  SimpleCov.formatter = SimpleCov::Formatter::MultiFormatter.new(
      [
          SimpleCov::Formatter::LcovFormatter,
          SimpleCov::Formatter::HTMLFormatter
      ]
  )
  SimpleCov::Formatter::LcovFormatter.config do |c|
    c.report_with_single_file = true
    c.single_report_path = 'coverage/lcov.info'
  end
end

# use this to easily run a single test
RSpec.configure do |config|
  #config.filter_run_when_matching :focus
end

# set up a logger global variable for unit testing, but set it to only show fatals
$logger = Logger.new "decent_ci_testing.log", 1
$logger.level = Logger::FATAL
