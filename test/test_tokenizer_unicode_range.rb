# encoding: utf-8

# Unicode-range tokens are only produced when the `:unicode_ranges` option is
# enabled, which matches browsers, since they only tokenize unicode ranges when
# parsing the value of a `unicode-range` descriptor.

require_relative 'support/common'

describe 'Crass::Tokenizer unicode ranges' do
  make_my_diffs_pretty!
  parallelize_me!

  it 'should not tokenize unicode ranges by default' do
    assert_equal(
      [:ident, :delim, :function, :ident, :')', :whitespace, :ident, :delim, :ident,
        :whitespace, :ident, :number, :dimension],
      CT.tokenize('u+expression(x) u+button U+0-7F').map {|token| token[:node] }
    )
  end

  it 'should tokenize unicode ranges when :unicode_ranges is true' do
    tokens = CT.tokenize('u+expression(x) U+0-7F U+4??', :unicode_ranges => true)

    assert_equal(
      [:unicode_range, :function, :ident, :')', :whitespace, :unicode_range,
        :whitespace, :unicode_range],
      tokens.map {|token| token[:node] }
    )

    assert_equal([[14, 14], [0, 127], [1024, 1279]],
      tokens.select {|token| token[:node] == :unicode_range }.map {|token| [token[:start], token[:end]] })
  end

  it 'should pass :unicode_ranges through the parser' do
    tree = Crass.parse_properties('unicode-range: U+0-7F', :unicode_ranges => true)
    assert_equal([:whitespace, :unicode_range], tree[0][:children].map {|node| node[:node] })

    tree = Crass.parse_properties('unicode-range: U+0-7F')
    assert_equal([:whitespace, :ident, :number, :dimension], tree[0][:children].map {|node| node[:node] })
  end
end
