# encoding: utf-8
require_relative 'token-scanner'
require_relative 'tokenizer'

module Crass

  # Parses a CSS string or list of tokens.
  #
  # 5. https://www.w3.org/TR/2013/WD-css-syntax-3-20130919/#parsing
  class Parser
    BLOCK_END_TOKENS = {
      :'{' => :'}',
      :'[' => :']',
      :'(' => :')'
    }

    # Default maximum nesting depth for simple blocks and functions. This is far
    # higher than any legitimate CSS needs, but far below the depth at which
    # Ruby would raise `SystemStackError` while recursively parsing nested
    # constructs.
    #
    # Keeping this low also bounds memory usage: each nested simple block and
    # function retains a `:tokens` array spanning its descendants for
    # serialization, so the total serialization metadata grows with nesting
    # depth. A modest limit prevents deeply nested (but otherwise valid) input
    # from amplifying memory disproportionately.
    #
    # It can be overridden with the `:maximum_depth` option.
    DEFAULT_MAXIMUM_DEPTH = 25

    # Kinds of tokens (see {FUSING_TOKEN_KINDS}) that would fuse with a
    # preceding ident-like token, such as an ident or a dimension.
    IDENT_LIKE_FUSING_KINDS = [:bad_url, :cdc, :dimension, :function, :ident,
      :number, :percentage, :url, '-'].freeze

    # Maps the kind of a token (see {token_kinds}) to the kinds of tokens that
    # would be tokenized differently if they immediately followed it. This is
    # based on the table in the "Serialization" section of the CSS Syntax spec,
    # with additions for tokens that only Crass produces and for `<!--` and
    # `-->`. A token's kind is its type, except that a `:delim` token's kind is
    # its raw text.
    #
    # For example, the ident `u` followed by the function `rl(` would be
    # tokenized as the function `url(`, and the delims `/` and `*` would be
    # tokenized as the start of a comment.
    #
    # https://drafts.csswg.org/css-syntax/#serialization
    FUSING_TOKEN_KINDS = {
      :at_keyword => IDENT_LIKE_FUSING_KINDS,
      :dimension  => IDENT_LIKE_FUSING_KINDS,
      :hash       => IDENT_LIKE_FUSING_KINDS,
      :ident      => (IDENT_LIKE_FUSING_KINDS + ['(']).freeze,
      :number     => [:bad_url, :cdc, :dimension, :function, :ident, :number,
                      :percentage, :url, '%'].freeze,

      # The ident `--` followed by `>` would be tokenized as `-->`.
      :dashdash   => (IDENT_LIKE_FUSING_KINDS + ['(', '>']).freeze,

      # A Unicode range (see the `:unicode_ranges` option) like `U+0-7F` is
      # tokenized as an ident followed by numbers and dimensions when ranges
      # aren't allowed, and a following `?` could become part of the range when
      # they are.
      :unicode_range => (IDENT_LIKE_FUSING_KINDS + ['%', '(', '?']).freeze,

      # `U+` or `u+` followed by a hex digit or `?` is tokenized as a Unicode
      # range when ranges are allowed, as when browsers parse a `unicode-range`
      # descriptor. See {stringify_token} for the `u+` kind.
      'u'  => (IDENT_LIKE_FUSING_KINDS + ['(', '+']).freeze,
      'u+' => [:dimension, :function, :ident, :number, :percentage, '?'].freeze,

      # `<` followed by `!--`, or `<!` followed by `--`, would be tokenized as
      # `<!--`. See {stringify_token} for the `<!` kind.
      '<'  => ['!'].freeze,
      '<!' => [:cdc, :function, :ident].freeze,

      '#' => IDENT_LIKE_FUSING_KINDS,
      '+' => [:dimension, :number, :percentage].freeze,
      '-' => IDENT_LIKE_FUSING_KINDS,
      '.' => [:dimension, :number, :percentage].freeze,
      '/' => ['*'].freeze,
      '@' => [:bad_url, :cdc, :function, :ident, :url, '-'].freeze,

      # Crass tokenizes these followed by `=` (or `|` followed by `|`) as a
      # single match or column token.
      '$' => ['='].freeze,
      '^' => ['='].freeze,
      '|' => ['=', '|'].freeze,
      '~' => ['='].freeze,

      # With `:preserve_hacks` enabled, Crass tokenizes `*` followed by a name
      # as a single token (the IE `*` hack).
      '*' => ['=', :bad_url, :function, :ident, :url].freeze
    }.freeze

    # Kinds (see {token_kinds}) of a token that can't fuse with anything.
    NO_TOKEN_KINDS = [nil, nil].freeze

    # Matches a code point that may appear in a name without being escaped.
    #
    # https://drafts.csswg.org/css-syntax/#ident-code-point
    RE_NAME_CODE_POINT = /[-0-9A-Z_a-z\u00b7\u00c0-\u00d6\u00d8-\u00f6\u00f8-\u037d\u037f-\u1fff\u200c\u200d\u203f\u2040\u2070-\u218f\u2c00-\u2fef\u3001-\ud7ff\uf900-\ufdcf\ufdf0-\ufffd\u{10000}-\u{10ffff}]/

    # Matches a `u`, possibly escaped. Firefox accepts an escaped `u` at the
    # start of a Unicode range in a `unicode-range` descriptor.
    RE_U = /(?:[Uu]|\\[Uu]|\\0{0,4}[57]5[ \t\n]?)/

    # Matches the end of a string that could be the start of a Unicode range.
    RE_UNICODE_RANGE_PREFIX = /#{RE_U}(?=\+|\z)[-+?0-9A-Fa-f]*\z/

    # Maps token types to their kinds (see {token_kinds}) when they don't depend
    # on anything other than the type.
    TOKEN_TYPE_KINDS = {
      :'('           => ['(', nil].freeze,
      :at_keyword    => [nil, :at_keyword].freeze,
      :bad_string    => [nil, :bad_string].freeze,
      :bad_url       => [:bad_url, nil].freeze,
      :cdc           => [:cdc, nil].freeze,
      :dimension     => [:dimension, :dimension].freeze,
      :function      => [:function, nil].freeze,
      :hash          => [nil, :hash].freeze,
      :ident         => [:ident, :ident].freeze,
      :number        => [:number, :number].freeze,
      :percentage    => [:percentage, nil].freeze,
      :unicode_range => [:ident, :unicode_range].freeze,
      :url           => [:url, nil].freeze,
      :whitespace    => [:whitespace, nil].freeze
    }.freeze

    # Matches raw CSS text that ends with an unescaped backslash.
    TRAILING_BACKSLASH = /(?<!\\)(?:\\\\)*\\\z/

    # Matches raw CSS text that ends with a hex escape, like `\72`.
    TRAILING_HEX_ESCAPE = /(?<!\\)(?:\\\\)*\\[0-9A-Fa-f]{1,6}\z/

    # Allow the lookup tables above to be used from any Ractor.
    if defined?(Ractor)
      Ractor.make_shareable(FUSING_TOKEN_KINDS)
      Ractor.make_shareable(NO_TOKEN_KINDS)
      Ractor.make_shareable(TOKEN_TYPE_KINDS)
    end

    # -- Class Methods ---------------------------------------------------------

    # Parses CSS properties (such as the contents of an HTML element's `style`
    # attribute) and returns a parse tree.
    #
    # See {Crass.parse} for _options_.
    #
    # 5.3.6. https://www.w3.org/TR/2013/WD-css-syntax-3-20130919/#parse-a-list-of-declarations
    def self.parse_properties(input, options = {})
      Parser.new(input, options).parse_properties
    end

    # Parses CSS rules (such as the content of a `@media` block) and returns a
    # parse tree. The only difference from {parse_stylesheet} is that CDO/CDC
    # nodes (`<!--` and `-->`) aren't ignored.
    #
    # See {Crass.parse} for _options_.
    #
    # 5.3.3. https://www.w3.org/TR/2013/WD-css-syntax-3-20130919/#parse-a-list-of-rules
    def self.parse_rules(input, options = {})
      parser = Parser.new(input, options)
      rules  = parser.consume_rules

      rules.map do |rule|
        if rule[:node] == :qualified_rule
          parser.create_style_rule(rule)
        else
          rule
        end
      end
    end

    # Parses a CSS stylesheet and returns a parse tree.
    #
    # See {Crass.parse} for _options_.
    #
    # 5.3.2. https://www.w3.org/TR/2013/WD-css-syntax-3-20130919/#parse-a-stylesheet
    def self.parse_stylesheet(input, options = {})
      parser = Parser.new(input, options)
      rules  = parser.consume_rules(:top_level => true)

      rules.map do |rule|
        if rule[:node] == :qualified_rule
          parser.create_style_rule(rule)
        else
          rule
        end
      end
    end

    # Converts a node or array of nodes into a CSS string based on their
    # original tokenized input.
    #
    # An `:at_rule` is serialized from its `:name`, `:prelude`, and `:block`, a
    # `:simple_block` from its `:start`, `:value`, and `:end`, a `:style_rule`
    # from its selector's `:tokens` and its `:children`, and any other node
    # from its `:raw` text or, if it has none, its `:tokens` (for example, a
    # property is serialized from its `:tokens`, not its `:children`). To
    # remove a node from the CSS string, remove it from the array that's
    # serialized.
    #
    # If two serialized tokens that weren't adjacent in the original input (for
    # example, because a comment between them was discarded or excluded, or a
    # node between them was removed) would be tokenized as something else when
    # adjacent, an empty comment (`/**/`) is inserted between them. Similarly,
    # a newline is inserted after a bad string or `\` delim if the newline that
    # originally followed it was removed. This ensures that the CSS string is
    # tokenized the same way as the serialized tokens. For example,
    # `u/**/rl(x)` won't be serialized as the URL `url(x)`.
    #
    # Whether two tokens were adjacent is determined by their `:pos` and `:raw`
    # properties, so if you change a token's `:raw` text, also remove its
    # `:pos`.
    #
    # One exception: a `url(` function token is only tokenized as a function
    # when it's followed by a quoted string, so if that string is removed (as
    # opposed to the entire function), the function will be serialized as a
    # URL. Remove the entire function instead.
    #
    # Options:
    #
    #   * **:exclude_comments** - When `true`, comments will be excluded, except
    #     for any empty comments inserted to keep tokens separate.
    #
    def self.stringify(nodes, options = {})
      string = String.new
      state  = {}

      stringify_nodes(nodes, options, string, state)

      # A bad string or a `\\` delim at the end still needs the newline that
      # followed it in the original input (see {stringify_token}).
      if state[:kind] == :bad_string || state[:kind] == '\\'.freeze
        append_separator(string, "\n".freeze)
      end

      string
    end

    # Appends the given ASCII _separator_ to _string_ in _string_'s encoding.
    def self.append_separator(string, separator)
      encoding = string.encoding

      unless encoding.ascii_compatible?
        # Encodings like UTF-16 would add a byte order mark, so use the byte
        # order of _string_ instead.
        target = if encoding == Encoding::UTF_16
          string.getbyte(0) == 0xFF && string.getbyte(1) == 0xFE ?
            Encoding::UTF_16LE : Encoding::UTF_16BE
        elsif encoding == Encoding::UTF_32
          string.getbyte(0) == 0xFF && string.getbyte(1) == 0xFE ?
            Encoding::UTF_32LE : Encoding::UTF_32BE
        else
          encoding
        end

        begin
          separator = separator.encode(target).force_encoding(encoding)
        rescue EncodingError
          # There's no converter, so assume the encoding represents ASCII as
          # ASCII bytes.
          separator = separator.dup.force_encoding(encoding)
        end
      end

      string << separator
    end

    # Escapes the given _name_ so that it will be tokenized as a single name
    # with the same value, and returns it.
    #
    # https://drafts.csswg.org/cssom/#serialize-an-identifier
    def self.escape_name(name)
      original = name
      name     = utf8(name)

      if name =~ /\A(?:-?[A-Za-z_]|--)[-0-9A-Za-z_]*\z/
        escaped = name
      else
        escaped = escape_name_code_points(name)
      end

      # Return the name in its original encoding if possible, so that it can
      # still be combined with other strings in that encoding. A binary name's
      # bytes were interpreted as UTF-8 (see {utf8}).
      return escaped if original.encoding == Encoding::UTF_8

      if original.encoding == Encoding::ASCII_8BIT
        if original.dup.force_encoding(Encoding::UTF_8).valid_encoding?
          return escaped.dup.force_encoding(Encoding::ASCII_8BIT)
        end
      else
        begin
          return escaped.encode(original.encoding)
        rescue EncodingError
          # Fall through.
        end
      end

      # The name can't be represented in its original encoding, so escape
      # non-ASCII characters to make it compatible with any ASCII-compatible
      # encoding.
      escaped.gsub(/[^\u0000-\u007f]/) {|char| "\\#{char.ord.to_s(16)} " }
    end

    # Escapes the code points in the given UTF-8 _name_ as described in
    # {escape_name} and returns the result.
    def self.escape_name_code_points(name)
      escaped = String.new

      name.each_char.with_index do |char, index|
        if char == "\u0000"
          escaped << "\ufffd"
        elsif char =~ /[\u0001-\u001f\u007f]/ ||
            (index == 0 && char =~ /[0-9]/) ||
            (index == 1 && char =~ /[0-9]/ && name[0] == '-')
          escaped << "\\#{char.ord.to_s(16)} "
        elsif index == 0 && char == '-' && name.length == 1
          escaped << '\\-'
        elsif char =~ RE_NAME_CODE_POINT
          escaped << char
        else
          escaped << '\\' << char
        end
      end

      escaped
    end

    # Returns `true` if _text_ would be tokenized as part of a Unicode range
    # that starts in the text at the end of _string_ when Unicode ranges are
    # allowed, as when browsers parse a `unicode-range` descriptor.
    def self.range_fuses?(string, text)
      # A Unicode range is at most 15 characters long (like `U+000000-10FFFF`),
      # and 64 bytes is enough for 15 characters in any encoding. The bytes are
      # copied individually because a substring could share _string_'s buffer,
      # which would then be copied in full the next time _string_ is appended
      # to.
      tail = String.new

      ((string.bytesize > 64 ? string.bytesize - 64 : 0)...string.bytesize).each do |index|
        tail << string.getbyte(index)
      end

      tail = utf8(tail.force_encoding(string.encoding))
      tail = tail[-15, 15] if tail.length > 15

      # A Unicode range that includes the start of _text_ would have to start
      # with the last `u` in _tail_, followed only by characters that can be
      # part of a Unicode range.
      return false unless (match = RE_UNICODE_RANGE_PREFIX.match(tail))

      # Crass only tokenizes a Unicode range that starts with a literal `u`.
      prefix    = match[0].sub(/\A#{RE_U}/, 'U'.freeze)
      tokenizer = Tokenizer.new(prefix + text, :preserve_comments => true,
        :unicode_ranges => true)

      length = 0
      token  = nil

      while length < prefix.length && (token = tokenizer.consume)
        length += token[:raw].length
      end

      return true if length != prefix.length

      # A `u` followed by a `+` could start a Unicode range with whatever
      # follows the `+`.
      text.start_with?('+'.freeze) && !!token &&
        (token[:raw] == 'u'.freeze || token[:raw] == 'U'.freeze)
    end

    # Returns the String that `string << value` would append to _string_.
    def self.string_for(string, value)
      if value.is_a?(String)
        value
      elsif value.is_a?(Integer)
        value.chr(string.encoding)
      else
        String.new << value
      end
    end

    # Recursively stringifies _nodes_ into _string_. See {stringify}.
    def self.stringify_nodes(nodes, options, string, state)
      nodes = [nodes] unless nodes.is_a?(Array)

      nodes.each do |node|
        next if node.nil?

        case node[:node]
        when :at_rule
          keyword = node[:tokens] && node[:tokens].first

          unless keyword && keyword[:node] == :at_keyword &&
              keyword[:value] == node[:name]

            keyword = nil
          end

          name = string_for(string, node[:name])

          stringify_token(string, state, '@' + escape_name(name), nil,
            :at_keyword, keyword)

          stringify_nodes(node[:prelude], options, string, state)

          if node[:block]
            stringify_token(string, state, '{', nil, nil)
            stringify_nodes(node[:block], options, string, state)
            stringify_token(string, state, '}', nil, nil)
          else
            stringify_token(string, state, ';', nil, nil)
          end

        when :comment
          unless options[:exclude_comments]
            stringify_token(string, state, node[:raw], nil, nil, node)
          end

        when :simple_block
          opening = node[:tokens] && node[:tokens].first
          opening = nil unless opening && opening[:raw] == node[:start]

          stringify_token(string, state, node[:start], node[:start], nil, opening)
          stringify_nodes(node[:value], options, string, state)
          stringify_token(string, state, node[:end], nil, nil)

        when :style_rule
          stringify_nodes(node[:selector][:tokens], options, string, state)
          stringify_token(string, state, '{', nil, nil)
          stringify_nodes(node[:children], options, string, state)
          stringify_token(string, state, '}', nil, nil)

        else
          if node.key?(:raw)
            raw = node[:raw]
            raw = string_for(string, raw) unless raw.is_a?(String)

            text        = utf8(raw)
            first, last = token_kinds(node, text)

            stringify_token(string, state, raw, first, last, node, text)
          elsif node.key?(:tokens)
            stringify_nodes(node[:tokens], options, string, state)
          end
        end
      end
    end

    # Appends the given _raw_ CSS for a single token to _string_, preceded by
    # an empty comment (or a newline) if it would otherwise fuse with the
    # previous token appended to _string_. _first_ and _last_ are the token's
    # kinds (see {token_kinds}), _source_ is the token's original token (with
    # `:pos` and `:raw` properties), if known, and _text_ is _raw_ as valid
    # UTF-8, if already known. _state_ tracks the previous token.
    def self.stringify_token(string, state, raw, first, last, source = nil,
        text = nil)

      raw = string_for(string, raw) unless raw.is_a?(String)

      # A token with no raw text is treated as if it had been removed.
      return if raw.empty?

      text     ||= utf8(raw)
      previous = state[:kind]
      separate = false

      # A delim whose raw text was changed isn't where its position says it is.
      edited = source && source[:node] == :delim && source.key?(:value) &&
        source[:value] != text

      adjacent = !edited && !state[:edited] && source && source[:pos] &&
        state[:end] == source[:pos]

      if state[:dangling_escape]
        # The previous token ends with a backslash that was at the end of the
        # original input, which means U+FFFD. Complete the escape so that it
        # doesn't escape the start of this token.
        append_separator(string, 'fffd '.freeze)
        state[:raw] += 'fffd '.freeze
      end

      if previous == :bad_string || previous == '\\'.freeze
        # A bad string or a `\` delim is followed by a newline in the original
        # input. Without the newline, the token would continue into whatever
        # follows it, and an empty comment wouldn't help.
        unless text.start_with?("\n".freeze)
          append_separator(string, "\n".freeze)
          separate = true
        end

      elsif first.nil?
        # This token can't fuse with a preceding token.

      elsif state[:hex_escape] && first == :whitespace
        # The previous token ends in a hex escape, which would consume a
        # single whitespace character that follows it.
        append_separator(string, '/**/'.freeze)
        separate = true

      elsif !adjacent && state[:u_end] && string.bytesize - state[:u_end] < 64 &&
          text =~ /\A[-+?0-9A-Fa-f]/ && range_fuses?(string, text)
        # When parsing a `unicode-range` descriptor, browsers would tokenize
        # this token as part of a Unicode range (like `U+4??`) that started
        # before it.
        append_separator(string, '/**/'.freeze)
        separate = true

      elsif (previous && (followers = FUSING_TOKEN_KINDS[previous]) &&
          followers.include?(first)) || (state[:range_tail] &&
          FUSING_TOKEN_KINDS[:unicode_range].include?(first))

        signed = (first == :number || first == :dimension ||
          first == :percentage) && text.start_with?('+'.freeze, '-'.freeze)

        if previous == '<!'.freeze
          separate = text.start_with?('--'.freeze)

        elsif adjacent || (signed && !state[:range_tail] &&
            (previous == :dimension || previous == :ident || previous == :number))

          # Tokens that were adjacent in the original input were already
          # tokenized as they appear, so they don't need to be separated.
          # Their raw text is checked too, in case they came from different
          # inputs whose positions happen to line up.
          #
          # A name or number followed by a signed number can only fuse in a few
          # cases (like `1e` followed by `+2`, or `n` followed by `-1`), which
          # the same check catches even if they weren't adjacent. A number
          # can't absorb a signed number at all, so that's skipped.
          prefix = state[:raw]

          unless previous == :number && signed
            hack  = prefix.length > 1 && prefix.start_with?('*'.freeze)
            token = Tokenizer.new(prefix + text, :preserve_hacks => hack,
              :unicode_ranges => previous == :unicode_range).consume

            separate = !token || token[:raw] != prefix
          end

        else
          separate = true
        end

        append_separator(string, '/**/'.freeze) if separate
      end

      string << raw

      pos      = source && source[:pos]
      original = source && source[:raw]

      state[:end] = pos.is_a?(Integer) && original.is_a?(String) ?
        pos + original.length : nil

      state[:raw]    = text
      state[:edited] = edited

      # Where the last `u` (possibly escaped) that could start a Unicode range
      # was written (see {range_fuses?}).
      state[:u_end] = string.bytesize if text.count('Uu\\'.freeze) > 0


      if last && text.include?('\\'.freeze)
        state[:hex_escape]      = !!(text =~ TRAILING_HEX_ESCAPE)
        state[:dangling_escape] = last != '\\'.freeze && !!(text =~ TRAILING_BACKSLASH)
      else
        state[:hex_escape] = state[:dangling_escape] = false
      end

      # Browsers tokenize the end of a Unicode range (like `u+abc`) and any
      # names, numbers, or `-` delims that immediately follow it as a single
      # ident or number, which may fuse with later tokens differently than the
      # last of these tokens would on its own.
      state[:range_tail] = last == :unicode_range || (state[:range_tail] &&
        !separate && (first == :dimension || first == :ident ||
        first == :number || first == '-'.freeze))

      # A `!` that immediately follows a `<` could form `<!--`, and a `+` that
      # immediately follows a `u` could form a Unicode range.
      state[:kind] = if separate
        last
      elsif last == '!'.freeze && previous == '<'.freeze
        '<!'.freeze
      elsif last == '+'.freeze && previous == 'u'.freeze
        'u+'.freeze
      else
        last
      end
    end

    # Returns the kinds (see {FUSING_TOKEN_KINDS}) of the given _token_, whose
    # raw text is _raw_ (as valid UTF-8), as a two-element array. The first
    # element is the kind that determines whether the token fuses with a
    # preceding token, and the second is the kind that determines whether it
    # fuses with a following token. Either may be `nil` if the token can't fuse
    # in that direction.
    def self.token_kinds(token, raw)
      type = token[:node]

      kinds = case type
      when :column, :dash_match, :delim, :include_match, :prefix_match,
          :substring_match, :suffix_match
        # A delim's kind is its raw text. Browsers tokenize the others as a
        # pair of delims, like `|` and `=`. The first delim matters because `/`
        # followed by `*=` would start a comment.
        [raw[0], raw[-1]]

      else
        TOKEN_TYPE_KINDS[type] || NO_TOKEN_KINDS
      end

      if type != :delim && raw.start_with?('*'.freeze)
        # With `:preserve_hacks` enabled, the IE `*` hack (like `*color`) is
        # tokenized as a single token whose raw text includes the `*`, but
        # browsers tokenize the `*` as a separate delim, which would start a
        # comment if it followed a `/`.
        ['*', kinds[1]]
      elsif type == :ident && raw == '--'.freeze
        [kinds[0], :dashdash]
      elsif type == :ident && (token[:value] == 'u'.freeze || token[:value] == 'U'.freeze)
        [kinds[0], 'u']
      else
        kinds
      end
    end

    # Returns _string_ as valid UTF-8 so that it can be inspected safely. A
    # binary string's bytes (or the bytes of a string that can't be converted
    # to UTF-8) are interpreted as UTF-8, and invalid bytes are replaced with
    # U+FFFD.
    def self.utf8(string)
      return string if string.encoding == Encoding::UTF_8 && string.valid_encoding?

      begin
        if string.encoding == Encoding::UTF_8 ||
            string.encoding == Encoding::ASCII_8BIT

          string = string.dup.force_encoding(Encoding::UTF_8)
        else
          string = string.encode(Encoding::UTF_8, :invalid => :replace,
            :undef => :replace)
        end
      rescue EncodingError
        # There's no converter to UTF-8, so interpret the bytes as UTF-8.
        string = string.dup.force_encoding(Encoding::UTF_8)
      end

      return string if string.valid_encoding?

      string.encode(Encoding::UTF_16LE, :invalid => :replace,
        :undef => :replace).encode(Encoding::UTF_8)
    end

    private_class_method :append_separator, :escape_name,
      :escape_name_code_points, :range_fuses?, :string_for,
      :stringify_nodes, :stringify_token, :token_kinds, :utf8

    # -- Instance Methods ------------------------------------------------------

    # {TokenScanner} wrapping the tokens generated from this parser's input.
    attr_reader :tokens

    # Initializes a parser based on the given _input_, which may be a CSS string
    # or an array of tokens.
    #
    # See {Crass.parse} for _options_.
    def initialize(input, options = {})
      unless input.kind_of?(Enumerable)
        input = Tokenizer.tokenize(input, options)
      end

      @depth = 0
      @maximum_depth = options[:maximum_depth] || DEFAULT_MAXIMUM_DEPTH
      @tokens = TokenScanner.new(input)
    end

    # Consumes an at-rule and returns it.
    #
    # 5.4.2. https://www.w3.org/TR/2013/WD-css-syntax-3-20130919/#consume-at-rule
    def consume_at_rule(input = @tokens)
      rule = {}

      rule[:tokens] = input.collect do
        rule[:name]    = input.consume[:value]
        rule[:prelude] = []

        while token = input.consume
          node = token[:node]

          if node == :comment # Non-standard.
            next

          elsif node == :semicolon
            break

          elsif node === :'{'
            # Note: The spec says the block should _be_ the consumed simple
            # block, but Simon Sapin's CSS parsing tests and tinycss2 expect
            # only the _value_ of the consumed simple block here. I assume I'm
            # interpreting the spec too literally, so I'm going with the
            # tinycss2 behavior.
            rule[:block] = consume_simple_block(input)[:value]
            break

          elsif node == :simple_block && token[:start] == '{'
            # Note: The spec says the block should _be_ the simple block, but
            # Simon Sapin's CSS parsing tests and tinycss2 expect only the
            # _value_ of the simple block here. I assume I'm interpreting the
            # spec too literally, so I'm going with the tinycss2 behavior.
            rule[:block] = token[:value]
            break

          else
            input.reconsume
            rule[:prelude] << consume_component_value(input)
          end
        end
      end

      create_node(:at_rule, rule)
    end

    # Consumes a component value and returns it, or `nil` if there are no more
    # tokens.
    #
    # 5.4.6. https://www.w3.org/TR/2013/WD-css-syntax-3-20130919/#consume-a-component-value
    def consume_component_value(input = @tokens)
      return nil unless token = input.consume

      case token[:node]
      when :'{', :'[', :'('
        consume_simple_block(input)

      when :function
        if token.key?(:name)
          # This is a parsed function, not a function token. This step isn't
          # mentioned in the spec, but it's necessary to avoid re-parsing
          # functions that have already been parsed.
          token
        else
          consume_function(input)
        end

      else
        token
      end
    end

    # Consumes a declaration and returns it, or `nil` on parse error.
    #
    # 5.4.5. https://www.w3.org/TR/2013/WD-css-syntax-3-20130919/#consume-a-declaration
    def consume_declaration(input = @tokens)
      declaration = {}
      value       = []

      declaration[:tokens] = input.collect do
        declaration[:name] = input.consume[:value]

        next_token = input.peek

        while next_token && next_token[:node] == :whitespace
          input.consume
          next_token = input.peek
        end

        unless next_token && next_token[:node] == :colon
          # Parse error.
          #
          # Note: The spec explicitly says to return nothing here, but Simon
          # Sapin's CSS parsing tests expect an error node.
          return create_node(:error, :value => 'invalid')
        end

        input.consume

        until input.peek.nil?
          value << consume_component_value(input)
        end
      end

      # Look for !important.
      important_tokens = value.reject {|token|
        node = token[:node]
        node == :whitespace || node == :comment || node == :semicolon
      }.last(2)

      if important_tokens.size == 2 &&
          important_tokens[0][:node] == :delim &&
          important_tokens[0][:value] == '!' &&
          important_tokens[1][:node] == :ident &&
          important_tokens[1][:value].downcase == 'important'

        declaration[:important] = true
        excl_index = value.index(important_tokens[0])

        # Technically the spec doesn't require us to trim trailing tokens after
        # the !important, but Simon Sapin's CSS parsing tests expect it and
        # tinycss2 does it, so we'll go along with the cool kids.
        value.slice!(excl_index, value.size - excl_index)
      else
        declaration[:important] = false
      end

      declaration[:value] = value
      create_node(:declaration, declaration)
    end

    # Consumes a list of declarations and returns them.
    #
    # By default, the returned list may include `:comment`, `:semicolon`, and
    # `:whitespace` nodes, which is non-standard.
    #
    # Options:
    #
    #   * **:strict** - Set to `true` to exclude non-standard `:comment`,
    #     `:semicolon`, and `:whitespace` nodes.
    #
    # 5.4.4. https://www.w3.org/TR/2013/WD-css-syntax-3-20130919/#consume-a-list-of-declarations
    def consume_declarations(input = @tokens, options = {})
      declarations = []

      while token = input.consume
        case token[:node]

        # Non-standard: Preserve comments, semicolons, and whitespace.
        when :comment, :semicolon, :whitespace
          declarations << token unless options[:strict]

        when :at_keyword
          # When parsing a style rule, this is a parse error. Otherwise it's
          # not.
          input.reconsume
          declarations << consume_at_rule(input)

        when :ident
          decl_tokens = [token]

          while next_token = input.peek
            break if next_token[:node] == :semicolon
            decl_tokens << consume_component_value(input)
          end

          if decl = consume_declaration(TokenScanner.new(decl_tokens))
            declarations << decl
          end

        else
          # Parse error (invalid property name, etc.).
          #
          # Note: The spec doesn't say we should append anything to the list of
          # declarations here, but Simon Sapin's CSS parsing tests expect an
          # error node.
          declarations << create_node(:error, :value => 'invalid')
          input.reconsume

          while next_token = input.peek
            break if next_token[:node] == :semicolon
            consume_component_value(input)
          end
        end
      end

      declarations
    end

    # Consumes a function and returns it.
    #
    # 5.4.8. https://www.w3.org/TR/2013/WD-css-syntax-3-20130919/#consume-a-function
    def consume_function(input = @tokens)
      @depth += 1

      begin
        # Discard functions nested more deeply than the maximum allowed depth to
        # avoid exhausting the Ruby stack on maliciously nested input.
        return discard_block(input) if @depth > @maximum_depth

        function = {
          :name   => input.current[:value],
          :value  => [],
          :tokens => [input.current] # Non-standard, used for serialization.
        }

        function[:tokens].concat(input.collect {
          while token = input.consume
            case token[:node]
            when :')'
              break

            # Non-standard.
            when :comment
              next

            else
              input.reconsume
              function[:value] << consume_component_value(input)
            end
          end
        })

        create_node(:function, function)
      ensure
        @depth -= 1
      end
    end

    # Consumes a qualified rule and returns it, or `nil` if a parse error
    # occurs.
    #
    # 5.4.3. https://www.w3.org/TR/2013/WD-css-syntax-3-20130919/#consume-a-qualified-rule
    def consume_qualified_rule(input = @tokens)
      rule = {:prelude => []}

      rule[:tokens] = input.collect do
        while true
          unless token = input.consume
            # Parse error.
            #
            # Note: The spec explicitly says to return nothing here, but Simon
            # Sapin's CSS parsing tests expect an error node.
            return create_node(:error, :value => 'invalid')
          end

          if token[:node] == :'{'
            # Note: The spec says the block should _be_ the consumed simple
            # block, but Simon Sapin's CSS parsing tests and tinycss2 expect
            # only the _value_ of the consumed simple block here. I assume I'm
            # interpreting the spec too literally, so I'm going with the
            # tinycss2 behavior.
            rule[:block] = consume_simple_block(input)[:value]
            break
          elsif token[:node] == :simple_block && token[:start] == '{'
            # Note: The spec says the block should _be_ the simple block, but
            # Simon Sapin's CSS parsing tests and tinycss2 expect only the
            # _value_ of the simple block here. I assume I'm interpreting the
            # spec too literally, so I'm going with the tinycss2 behavior.
            rule[:block] = token[:value]
            break
          else
            input.reconsume
            rule[:prelude] << consume_component_value(input)
          end
        end
      end

      create_node(:qualified_rule, rule)
    end

    # Consumes a list of rules and returns them.
    #
    # 5.4.1. https://www.w3.org/TR/2013/WD-css-syntax-3-20130919/#consume-a-list-of-rules
    def consume_rules(flags = {})
      rules = []

      while token = @tokens.consume
        case token[:node]
          # Non-standard. Spec says to discard comments and whitespace, but we
          # keep them so we can serialize faithfully.
        when :comment, :whitespace
          rules << token

        when :cdc, :cdo
          unless flags[:top_level]
            @tokens.reconsume
            rule = consume_qualified_rule
            rules << rule if rule
          end

        when :at_keyword
          @tokens.reconsume
          rule = consume_at_rule
          rules << rule if rule

        else
          @tokens.reconsume
          rule = consume_qualified_rule
          rules << rule if rule
        end
      end

      rules
    end

    # Consumes and returns a simple block associated with the current input
    # token.
    #
    # 5.4.7. https://www.w3.org/TR/2013/WD-css-syntax-3-20130919/#consume-a-simple-block
    def consume_simple_block(input = @tokens)
      @depth += 1

      begin
        # Discard blocks nested more deeply than the maximum allowed depth to
        # avoid exhausting the Ruby stack on maliciously nested input.
        return discard_block(input) if @depth > @maximum_depth

        start_token = input.current[:node]
        end_token   = BLOCK_END_TOKENS[start_token]

        block = {
          :start  => start_token.to_s,
          :end    => end_token.to_s,
          :value  => [],
          :tokens => [input.current] # Non-standard. Used for serialization.
        }

        block[:tokens].concat(input.collect do
          while token = input.consume
            break if token[:node] == end_token

            input.reconsume
            block[:value] << consume_component_value(input)
          end
        end)

        create_node(:simple_block, block)
      ensure
        @depth -= 1
      end
    end

    # Discards an over-nested simple block or function without recursing, then
    # returns an `:error` node. Assumes `input.current` is the opening token (a
    # `{`, `[`, `(`, or function token).
    #
    # This is reached only when the configured maximum nesting depth is
    # exceeded. It iteratively consumes tokens up to the matching closing token
    # (tracking nested blocks and functions with an explicit stack) so that a
    # deeply nested construct can't exhaust the Ruby stack.
    def discard_block(input)
      opening = input.current

      stack = [opening[:node] == :function ? :')' : BLOCK_END_TOKENS[opening[:node]]]
      tokens = [opening] # Non-standard. Used for serialization.

      tokens.concat(input.collect do
        until stack.empty?
          break unless token = input.consume

          case token[:node]
          when :'{', :'[', :'('
            stack.push(BLOCK_END_TOKENS[token[:node]])
          when :function
            stack.push(:')')
          when stack.last
            stack.pop
          end
        end
      end)

      create_node(:error, :value => 'maximum-depth-exceeded', :tokens => tokens)
    end

    # Creates and returns a new parse node with the given _properties_.
    def create_node(type, properties = {})
      {:node => type}.merge!(properties)
    end

    # Parses the given _input_ tokens into a selector node and returns it.
    #
    # Doesn't bother splitting the selector list into individual selectors or
    # validating them. Feel free to do that yourself! It'll be fun!
    def create_selector(input)
      create_node(:selector,
        :value  => parse_value(input),
        :tokens => input)
    end

    # Creates a `:style_rule` node from the given qualified _rule_, and returns
    # it.
    def create_style_rule(rule)
      create_node(:style_rule,
        :selector => create_selector(rule[:prelude]),
        :children => parse_properties(rule[:block]))
    end

    # Parses a single component value and returns it.
    #
    # 5.3.7. https://www.w3.org/TR/2013/WD-css-syntax-3-20130919/#parse-a-component-value
    def parse_component_value(input = @tokens)
      input = TokenScanner.new(input) unless input.is_a?(TokenScanner)

      while input.peek && input.peek[:node] == :whitespace
        input.consume
      end

      if input.peek.nil?
        return create_node(:error, :value => 'empty')
      end

      value = consume_component_value(input)

      while input.peek && input.peek[:node] == :whitespace
        input.consume
      end

      if input.peek.nil?
        value
      else
        create_node(:error, :value => 'extra-input')
      end
    end

    # Parses a list of component values and returns an array of parsed tokens.
    #
    # 5.3.8. https://www.w3.org/TR/2013/WD-css-syntax-3-20130919/#parse-a-list-of-component-values
    def parse_component_values(input = @tokens)
      input  = TokenScanner.new(input) unless input.is_a?(TokenScanner)
      tokens = []

      while token = consume_component_value(input)
        tokens << token
      end

      tokens
    end

    # Parses a single declaration and returns it.
    #
    # 5.3.5. https://www.w3.org/TR/2013/WD-css-syntax-3-20130919/#parse-a-declaration
    def parse_declaration(input = @tokens)
      input = TokenScanner.new(input) unless input.is_a?(TokenScanner)

      while input.peek && input.peek[:node] == :whitespace
        input.consume
      end

      if input.peek.nil?
        # Syntax error.
        return create_node(:error, :value => 'empty')
      elsif input.peek[:node] != :ident
        # Syntax error.
        return create_node(:error, :value => 'invalid')
      end

      if decl = consume_declaration(input)
        return decl
      end

      # Syntax error.
      create_node(:error, :value => 'invalid')
    end

    # Parses a list of declarations and returns them.
    #
    # See {#consume_declarations} for _options_.
    #
    # 5.3.6. https://www.w3.org/TR/2013/WD-css-syntax-3-20130919/#parse-a-list-of-declarations
    def parse_declarations(input = @tokens, options = {})
      input = TokenScanner.new(input) unless input.is_a?(TokenScanner)
      consume_declarations(input, options)
    end

    # Parses a list of declarations and returns an array of `:property` nodes
    # (and any non-declaration nodes that were in the input). This is useful for
    # parsing the contents of an HTML element's `style` attribute.
    def parse_properties(input = @tokens)
      properties = []

      parse_declarations(input).each do |decl|
        unless decl[:node] == :declaration
          properties << decl
          next
        end

        children = decl[:value].dup
        children.pop if children.last && children.last[:node] == :semicolon

        properties << create_node(:property,
          :name      => decl[:name],
          :value     => parse_value(decl[:value]),
          :children  => children,
          :important => decl[:important],
          :tokens    => decl[:tokens])
      end

      properties
    end

    # Parses a single rule and returns it.
    #
    # 5.3.4. https://www.w3.org/TR/2013/WD-css-syntax-3-20130919/#parse-a-rule
    def parse_rule(input = @tokens)
      input = TokenScanner.new(input) unless input.is_a?(TokenScanner)

      while input.peek && input.peek[:node] == :whitespace
        input.consume
      end

      if input.peek.nil?
        # Syntax error.
        return create_node(:error, :value => 'empty')
      elsif input.peek[:node] == :at_keyword
        rule = consume_at_rule(input)
      else
        rule = consume_qualified_rule(input)
      end

      while input.peek && input.peek[:node] == :whitespace
        input.consume
      end

      if input.peek.nil?
        rule
      else
        # Syntax error.
        create_node(:error, :value => 'extra-input')
      end
    end

    # Returns the unescaped value of a selector name or property declaration.
    def parse_value(nodes)
      nodes  = [nodes] unless nodes.is_a?(Array)
      string = String.new

      nodes.each do |node|
        case node[:node]
        when :comment, :semicolon
          next

        when :at_keyword, :ident
          string << node[:value]

        when :function
          if node[:value].is_a?(String)
            string << node[:value]
            string << '('
          else
            string << parse_value(node[:tokens])
          end

        else
          if node.key?(:raw)
            string << node[:raw]
          elsif node.key?(:tokens)
            string << parse_value(node[:tokens])
          end
        end
      end

      string.strip
    end
  end

end
