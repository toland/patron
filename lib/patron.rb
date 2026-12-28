# typed: true
# frozen_string_literal: true

require 'patron/version'
require 'patron/session'
require 'patron/sse_client'

module Patron
  # @return [String] the version of the gem
  #: -> String
  def self.version = VERSION

  # @return [String] the default User-Agent header value
  #: -> String
  def self.user_agent_string = USER_AGENT_STRING

  USER_AGENT_STRING = "Patron/Ruby-#{VERSION}-#{libcurl_version}".freeze #: String
end
