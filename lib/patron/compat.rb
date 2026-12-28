# typed: true
# frozen_string_literal: true

# The positional-argument forms of the 0.x API, kept so that webmock's adapter and sniffer's
# wrapper keep working while they move to keywords. Each form warns once. Everything about them
# lives here on purpose, bar the one line in Session#request: to drop them, delete SessionArguments,
# ResponseArguments, hash_to_keywords and deprecated with the prepends at the bottom, that line,
# and spec/compat_spec.rb. See https://github.com/toland/patron/issues/209
#
# The old names of renamed attributes (RENAMED_ATTRIBUTES) live here too, and outlive the
# positional forms - this file stays for them: they keep working as Session and Request readers
# and writers, as keywords to Session.new and Request.new and as request options, and each warns once
module Patron
  module Compat
    # The old name of each renamed attribute, with its new one
    RENAMED_ATTRIBUTES = { cacert: :cert_bundle_path }.freeze #: Hash[Symbol, Symbol]

    PATRON_LIB = "#{__dir__}/".freeze #: String
    private_constant :PATRON_LIB

    # Kept per Ractor since a non-main Ractor may not touch module state, so each Ractor warns once
    #: -> Hash[untyped, bool]
    def self.warned = Ractor.current[:patron_compat_warned] ||= {}

    # uplevel counts frames up to the user's call site: deprecated -> shim method -> caller
    #: (String form, String replacement, ?uplevel: Integer) -> void
    def self.deprecated(form, replacement, uplevel: 2)
      return if warned[form]
      warned[form] = true
      warn "Patron: #{form} is deprecated and will be removed in a future release, use #{replacement} instead (https://github.com/toland/patron/issues/209)", uplevel: uplevel
    end

    # A renamed attribute is reached through Session and Request from several places, so the warning
    # names the first frame outside of Patron rather than a fixed number of frames up
    #: (Symbol old_name) -> Symbol
    def self.renamed(old_name)
      new_name = RENAMED_ATTRIBUTES.fetch(old_name)
      return new_name if warned[old_name]
      warned[old_name] = true
      uplevel = caller_locations(0)&.index { |location| !location.path.to_s.start_with?(PATRON_LIB) }
      warn "Patron: #{old_name} is deprecated, use #{new_name} instead", uplevel: uplevel || 0
      new_name
    end

    # @return [Hash] the options with renamed attributes given under their new names
    # @raise [ArgumentError] when an attribute is given under both its names
    #: (Hash[Symbol, untyped] options) -> Hash[Symbol, untyped]
    def self.rename_options(options)
      return options unless RENAMED_ATTRIBUTES.any? { |old_name, _| options.key?(old_name) }

      options.each_with_object({}) do |(name, value), renamed|
        name = renamed(name) if RENAMED_ATTRIBUTES.key?(name)
        raise ArgumentError, "#{name} is given twice, once under its old name" if renamed.key?(name)
        renamed[name] = value
      end
    end

    # The readers and writers under the old names
    module RenamedAttributes
      RENAMED_ATTRIBUTES.each do |old_name, new_name|
        # Not define_method, whose block would keep a non-main Ractor from calling these
        module_eval <<~RUBY, __FILE__, __LINE__ + 1
          def #{old_name} = public_send(Compat.renamed(:#{old_name}))
          def #{old_name}=(value)
            public_send(:"\#{Compat.renamed(:#{old_name})}=", value)
          end
        RUBY
      end
    end

    # Session.new(hash). The request(action, url, headers, options_hash) form is handled in
    # Session#request itself, see the comment there
    module SessionArguments
      #: (*untyped positional, **untyped options) ?{ (Session) -> void } -> void
      def initialize(*positional, **options, &block)
        options = Compat.hash_to_keywords("Patron::Session.new with a Hash", positional, options)
        super(**options, &block)
      end
    end

    # Response.new(url, status, redirect_count, header_data, body, default_charset = nil)
    module ResponseArguments
      POSITIONAL = %i[url status redirect_count header_data body default_charset].freeze #: Array[Symbol]

      #: (*untyped positional, **untyped keywords) -> Response
      def new(*positional, **keywords)
        return super(**keywords) if positional.empty?

        Compat.deprecated("Patron::Response.new with positional arguments", "keyword arguments")
        if positional.size > POSITIONAL.size
          raise ArgumentError, "wrong number of arguments (given #{positional.size}, expected 5..6)"
        end
        super(**POSITIONAL.zip(positional).to_h.compact, **keywords)
      end
    end

    #: (String form, Array[untyped] positional, Hash[Symbol, untyped] keywords) -> Hash[Symbol, untyped]
    def self.hash_to_keywords(form, positional, keywords)
      return keywords if positional.empty?
      unless positional.size == 1 && positional.first.is_a?(Hash)
        raise ArgumentError, "wrong number of arguments (given #{positional.size}, expected 0)"
      end

      deprecated(form, "keyword arguments", uplevel: 3)
      positional.first.transform_keys(&:to_sym).merge(keywords)
    end
  end

  Session.prepend(Compat::SessionArguments)
  Session.include(Compat::RenamedAttributes)
  Request.include(Compat::RenamedAttributes)
  Response.singleton_class.prepend(Compat::ResponseArguments)
end
