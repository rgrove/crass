# encoding: utf-8

require_relative 'support/common'
require_relative 'shared/parse_rules'

describe 'Crass::Parser' do
  make_my_diffs_pretty!
  parallelize_me!

  describe '#parse_stylesheet' do
    def parse(*args)
      CP.parse_stylesheet(*args)
    end

    behaves_like 'parsing a list of rules'

    it 'should not consume a `}` or `{` that follows a `*` in a name when :preserve_hacks is true' do
      tree = parse("a{color:red*}*{position:fixed}", :preserve_hacks => true)
      rules = tree.select { |n| n[:node] == :style_rule }

      assert_equal(["a", "*"], rules.map { |r| r[:selector][:value] })
      assert_equal(["position"],
        rules[1][:children].select { |n| n[:node] == :property }.map { |n| n[:name] })
    end
  end
end
