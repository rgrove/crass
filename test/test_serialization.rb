# encoding: utf-8
require_relative 'support/common'

describe 'Serialization' do
  make_my_diffs_pretty!
  parallelize_me!

  # Parse a bunch of real-world CSS and make sure it's the same when we
  # serialize it.
  Dir[File.join(File.dirname(__FILE__), 'support/serialization/*.css')].each do |filepath|
    it "should parse and serialize #{filepath}" do
      input = File.read(filepath)

      tree = Crass.parse(input,
        :preserve_comments => true,
        :preserve_hacks => true)

      assert_equal(input, CP.stringify(tree))
    end
  end

  # -- Regression tests --------------------------------------------------------
  it "should not omit a trailing semicolon when serializing a `@charset` rule" do
    css  = '@charset "utf-8";'
    tree = Crass.parse(css)

    assert_equal(css, CP.stringify(tree))
  end

  it "should reflect modifications made to the block of an `:at_rule`" do
    tree = Crass.parse(%[
      @media (screen) {
        .froggy { color: green; }
        .piggy { color: pink; }
      }
    ].strip)

    tree[0][:block] = Crass::Parser.parse_rules(".piggy { color: pink; }")

    assert_equal(
      "@media (screen) {.piggy { color: pink; }}",
      Crass::Parser.stringify(tree)
    )
  end

  it "should serialize a @page rule" do
    css = %[
      @page { margin: 2cm }

      @page :right {
        @top-center { content: "Preliminary edition" }
        @bottom-center { content: counter(page) }
      }

      @page {
        size: 8.5in 11in;
        margin: 10%;

        @top-left {
          content: "Hamlet";
        }
        @top-right {
          content: "Page " counter(page);
        }
      }
    ].strip

    tree = Crass.parse(css)
    assert_equal(css, Crass::Parser.stringify(tree))
  end

  # -- Token separation --------------------------------------------------------
  it "should not fuse tokens that were separated by a discarded comment" do
    [
      'background:u/**/rl(//evil.example/x)',
      'background:express/**/ion(alert(1))',
      'background:url/**/(x)',
      'background:image(u/**/rl(x))',
      'background:u\72/**/ l(x)',
      'content:"x" //**/* "*/a"'
    ].each do |css|
      assert_equal(css, CP.stringify(Crass.parse_properties(css)))
    end

    [
      'a/**/b{color:red}',
      '@im/**/port "x.css";',
      '@import u/**/rl(x);',
      '@media/**/screen{}',
      '</**/!--a{} <!/**/--b{} --/**/>c{}',
      'a{x:U+0/**/?;y:U/**/+abc;z:U+/**/abc;w:U+ff/**/(x);v:u+/**/.5;t:U+123456e3/**/%}',
      '@font-face{unicode-range:U+4/**/??,U+0/**/-7F,U+0u/**/+a,U+000000-000001U+4/**/??}',
      '@font-face{unicode-range:\\75+4/**/??,\\0055 +4/**/??,\\u+0/**/-7F,\\75/**/+4??}',
      'u+abcdef1/**/-{color:red}',
      'a{--x:u+a-/**/(x)}'
    ].each do |css|
      assert_equal(css, CP.stringify(Crass.parse(css)))
      assert_equal(css, CP.stringify(Crass.parse(css, :preserve_comments => true)))
    end

    [
      'a{x:U+0/**/?;y:U/**/+abc;z:U+/**/abc;w:U+ff/**/(x);v:u+/**/.5;t:U+123456e3/**/%}',
      'u+abcdef1/**/-{color:red}',
      'a{--x:u+a-/**/(x)}'
    ].each do |css|
      assert_equal(css, CP.stringify(Crass.parse(css, :unicode_ranges => true)))
      assert_equal(css, CP.stringify(Crass.parse(css, :preserve_comments => true, :unicode_ranges => true)))
    end
  end

  it "should not fuse tokens that were separated by an excluded comment" do
    tree = Crass.parse_properties('background:u/* x */rl(x)', :preserve_comments => true)
    assert_equal('background:u/**/rl(x)', CP.stringify(tree, :exclude_comments => true))

    tree = Crass.parse_properties('color:red /* x */ !/* y */important', :preserve_comments => true)
    assert_equal('color:red  !important', CP.stringify(tree, :exclude_comments => true))

    tree = Crass.parse('li:nth-child(2n/* x */+1){--a:10/* x */-5;--b:n/* x */-1;--c:1e/* x */+2}', :preserve_comments => true)
    assert_equal('li:nth-child(2n+1){--a:10-5;--b:n/**/-1;--c:1e/**/+2}', CP.stringify(tree, :exclude_comments => true))
  end

  it "should not separate tokens that were adjacent in the original CSS" do
    [
      'a:nth-child(2n+1),b:nth-child(-n+3){margin:1+2 ..5}',
      'a{--x:<!note;--y:1\78(foo);--z:#\61(b);--w:U+ff(x) u+-5}',
      'u+button,button+u{margin:0}',
      'a{--x:u+a-(x)}',
      '[title="blue"]+a{content:"blue"}body{color:blue}'
    ].each do |css|
      assert_equal(css, CP.stringify(Crass.parse(css)))
      assert_equal(css, CP.stringify(Crass.parse(css, :unicode_ranges => true)))
    end
  end

  it "should keep the newline after a bad string or `\\` delim if the whitespace node was removed" do
    ["one\\\ntwo", "\"one\ntwo"].each do |css|
      tokens = CT.tokenize(css).reject {|token| token[:node] == :whitespace }
      assert_equal(css, CP.stringify(tokens))
    end

    ["\\\n", "\"one\n"].each do |css|
      assert_equal(css, CP.stringify(CP.new(css).parse_component_value))
    end
  end

  it "should treat a token with empty raw text as removed" do
    tokens = CT.tokenize('12 34')
    tokens[1][:raw] = ''
    assert_equal('12/**/34', CP.stringify(tokens))
  end

  it "should classify a delim by its raw text" do
    tokens = CT.tokenize('!5')
    tokens[0][:raw] = '.'
    assert_equal('./**/5', CP.stringify(tokens))

    tokens = CT.tokenize('U!ABC', :unicode_ranges => true)
    tokens[1][:raw] = '+'
    assert_equal('U/**/+ABC', CP.stringify(tokens))

    tokens = CT.tokenize('U+4!')
    tokens[-1][:raw] = '?'
    assert_equal('U+4/**/?', CP.stringify(tokens))
  end

  it "should separate adjacent tokens from different inputs that would fuse" do
    tokens = CT.tokenize('a:bu') + CT.tokenize('/**/rl(x)')
    assert_equal('a:bu/**/rl(x)', CP.stringify(tokens))

    tokens = CT.tokenize("x\\") + CT.tokenize('blue')
    assert_equal("x\\fffd /**/blue", CP.stringify(tokens))
    assert_equal("x\\", CP.stringify(CT.tokenize("x\\")))
  end

  it "should serialize caller-constructed nodes with non-string or non-UTF-8 values" do
    tokens = CT.tokenize('é ') << {:node => :ident, :raw => 945}
    assert_equal('é α', CP.stringify(tokens))

    assert_equal('@café été;'.b, CP.stringify(
      :node    => :at_rule,
      :name    => 'café'.b,
      :prelude => [{:node => :whitespace, :raw => ' '}, {:node => :ident, :raw => 'été'.b}]
    ))

    assert_equal("\xFF\\61".b, CP.stringify(:node => :ident, :raw => "\xFF\\61").b)

    latin1 = 'café'.encode('ISO-8859-1')
    assert_equal('@café café;'.encode('ISO-8859-1'), CP.stringify(
      :node    => :at_rule,
      :name    => latin1,
      :prelude => [{:node => :whitespace, :raw => ' '}, {:node => :ident, :raw => latin1}]
    ))

    raw = "caf\xE9".dup.force_encoding('Windows-1258')
    assert_equal(raw, CP.stringify(:node => :ident, :raw => raw))

    tokens = CT.tokenize('red blue').reject {|token| token[:node] == :whitespace }
    tokens.each {|token| token[:raw] = token[:raw].encode('UTF-16LE') }
    assert_equal('red/**/blue'.encode('UTF-16LE'), CP.stringify(tokens))

    token = CT.tokenize("\\\n").first
    token[:raw] = token[:raw].encode('UTF-16')
    assert_equal([92, 10], CP.stringify(token).encode('UTF-8').codepoints)

    tokens = CT.tokenize('a/**/b')
    tokens.each {|token| token[:raw] = token[:raw].dup.force_encoding('ISO-2022-JP-2') }
    assert_equal('a/**/b', CP.stringify(tokens).dup.force_encoding('UTF-8'))

    name = "caf\xE9".b
    assert_equal("@caf\\fffd  caf\xE9;".b, CP.stringify(
      :node    => :at_rule,
      :name    => name,
      :prelude => [{:node => :whitespace, :raw => ' '}, {:node => :ident, :raw => name}]
    ))
  end

  it "should escape at-rule names that wouldn't otherwise be tokenized as names" do
    assert_equal('@x\{ } a{color:red}', CP.stringify(Crass.parse('@x\{ } a{color:red}')))

    assert_equal(
      '@import "x.css";@\31 x;@\-;@a\ b;@a\«c;',
      CP.stringify(Crass.parse('@\69mport "x.css";@\31 x;@\-;@a\ b;@a\ab c;'))
    )
  end
end
