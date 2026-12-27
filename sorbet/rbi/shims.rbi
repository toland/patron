# typed: strict
# frozen_string_literal: true

# Where Sorbet's own signatures are narrower than Ruby. Only for checking Patron, not shipped

class Encoding
  # nil unless set, which is the default
  sig { returns(T.nilable(Encoding)) }
  def self.default_internal; end
end

class IO
  # Takes anything that reads like an IO, such as a Patron::ResponseStream
  sig { params(src: T.untyped, dst: T.untyped, copy_length: T.nilable(Integer), src_offset: T.nilable(Integer)).returns(Integer) }
  def self.copy_stream(src, dst, copy_length = nil, src_offset = nil); end
end
