# frozen_string_literal: true

# The LocalSearch backend against a real localsearch indexer on a private
# bus (see PrivateLocalSearch); skipped on hosts without one, CI included.
RSpec.describe Pikuri::Fileindex::LocalSearch, 'against a private index' do
  # Odd folder names pin LocalSearch.file_uri to GLib's escaping: a mismatch
  # makes a folder filter or a read silently find nothing.
  ODD = "üml #;x'(1)"

  before(:all) do
    next unless PrivateLocalSearch.usable?

    @index = PrivateLocalSearch.new(
      { 'alpha/a.txt' => "The quick zebra jumps over the lazy dog near Prague.\nSecond line.\n",
      'beta/b.md' => 'A zebra, a mouse, and "quoted, commas" here.',
      'beta2/e.txt' => 'A zebra in the sibling folder whose name extends beta.',
      "#{ODD}/d.txt" => "A zebra in an oddly named folder.\nIts second line.\n",
      'rank/many.txt' => 'otter otter otter otter otter',
      'rank/one.txt' => "One otter among #{'many other plain words ' * 40}.",
      'code/walrus.rb' => "puts 'source code is indexed by name only'\n" },
      name_only: ['code/walrus.rb']
    ).start
  end

  after(:all) { @index&.stop }

  before { skip 'no localsearch-3 / dbus-daemon / tinysparql on this host' unless @index }

  def search(query, folders: [@index.corpus], limit: 25)
    described_class.search(query: Pikuri::Fileindex::Query.parse(query), limit: limit, folders: folders)
  end

  def relative(hits) = hits.map { |hit| hit[:path].delete_prefix("#{@index.corpus}/") }.sort

  it 'finds a word across the whole corpus, snippets intact' do
    hits = search('zebra')
    assert_equal ['alpha/a.txt', 'beta/b.md', 'beta2/e.txt', "#{ODD}/d.txt"], relative(hits)
    b = hits.find { |hit| hit[:path].end_with?('/b.md') }
    assert_equal 'A >>zebra<<, a mouse, and "quoted, commas" here.', b[:snippet]
    assert_equal 'A zebra, a mouse, and "quoted, commas" here.'.length, b[:text_size]
    assert_equal 'A zebra, a mouse, and "quoted, commas" here.', b[:text], 'short: shown whole'
  end

  it 'reports no text size for a file indexed by name only' do
    hits = search('walrus')
    assert_equal ['code/walrus.rb'], relative(hits)
    assert_nil hits.first[:text_size]
  end

  it 'limits a search to one folder, by whole path components' do
    assert_equal ['beta/b.md'], relative(search('zebra', folders: ["#{@index.corpus}/beta"]))
  end

  it 'searches under any of several folders' do
    assert_equal ['alpha/a.txt', 'beta/b.md'],
                 relative(search('zebra', folders: ["#{@index.corpus}/alpha", "#{@index.corpus}/beta"]))
  end

  it 'limits a search to a folder whose name needs escaping' do
    assert_equal ["#{ODD}/d.txt"], relative(search('zebra', folders: ["#{@index.corpus}/#{ODD}"]))
  end

  it 'lists every matching path, past any limit' do
    assert_equal ['alpha/a.txt', 'beta/b.md', 'beta2/e.txt', 'rank/many.txt', 'rank/one.txt', "#{ODD}/d.txt"],
                 described_class.paths(query: Pikuri::Fileindex::Query.parse('zebra otter'), folders: [@index.corpus])
                                .map { |path| path.delete_prefix("#{@index.corpus}/") }.sort
  end

  it 'matches a file holding any of the words, those holding more of them first' do
    hits = search('mouse walrus zebra')
    assert_equal 'beta/b.md', relative(hits.first(1)).first, 'zebra and mouse'
    assert_equal ['alpha/a.txt', 'beta/b.md', 'beta2/e.txt', 'code/walrus.rb', "#{ODD}/d.txt"], relative(hits)
  end

  it 'requires every word of a quoted group, in any order' do
    assert_equal ['beta/b.md'], relative(search('"mouse zebra"'))
  end

  it 'ranks the better match first, before the limit applies' do
    hits = search('otter', limit: 1)
    assert_equal ['rank/many.txt'], relative(hits)
  end

  it 'cuts a long text to a snippet of SNIPPET_WORDS words around the match' do
    one = search('otter').find { |hit| hit[:path].end_with?('/one.txt') }
    assert one[:snippet].start_with?('One >>otter<< among many'), one[:snippet]
    assert one[:snippet].end_with?('…'), one[:snippet]
    assert_equal described_class::SNIPPET_WORDS, one[:snippet].delete_suffix('…').split.size
    assert one[:text_size] > described_class::WHOLE_TEXT_CHARS, one[:text_size]
    assert_nil one[:text], 'too long to show whole'
  end

  it 'matches word stems' do
    assert_equal ['alpha/a.txt'], relative(search('jumping'))
  end

  it 'reads the full stored text, newlines included, of an oddly named file' do
    assert_equal "A zebra in an oddly named folder.\nIts second line.\n",
                 described_class.read_text("#{@index.corpus}/#{ODD}/d.txt")
  end

  it 'reads nil for a path the index does not hold' do
    assert_nil described_class.read_text("#{@index.corpus}/nope.txt")
  end

  it 'is ready once one folder holds a file' do
    assert_nil described_class.unavailable_reason(folders: ["#{@index.corpus}/nowhere", "#{@index.corpus}/alpha"])
  end

  it 'is not ready when no folder holds a file' do
    assert_includes described_class.unavailable_reason(folders: ["#{@index.corpus}/nowhere"]),
                    "nothing under #{@index.corpus}/nowhere is indexed"
  end

  it 'serves the fileindex_search tool end to end' do
    roots = Pikuri::Fileindex::Roots.new(dirs: [@index.corpus])
    out = Pikuri::Fileindex::Search.search(query: 'zebra', folder: "#{@index.corpus}/alpha",
                                           backend: described_class, roots: roots).to_s
    assert_includes out, "#{@index.corpus}/alpha/a.txt  (66 B of text, shown whole)\n  " \
                         "The quick zebra jumps over the lazy dog near Prague. Second line.\n"
    assert_includes out, 'Found 1 file, all shown'
  end

  it 'tells the tool how many matched beyond its limit' do
    roots = Pikuri::Fileindex::Roots.new(dirs: [@index.corpus])
    result = Pikuri::Fileindex::Search.search(query: 'zebra', limit: 1, backend: described_class, roots: roots)
    assert_equal 'Found 1 of 4 files', result.summary
  end

  it 'tells the tool how many files hold every word' do
    roots = Pikuri::Fileindex::Roots.new(dirs: [@index.corpus])
    out = Pikuri::Fileindex::Search.search(query: 'mouse zebra', backend: described_class, roots: roots).to_s
    assert out.start_with?("#{@index.corpus}/beta/b.md"), out
    assert_includes out, 'Found 4 files, all shown. 1 contains all of your words, shown first.'
  end

  # TinySPARQL's portal shows a Flatpak only the graphs its manifest grants; a
  # CONSTRAINT refuses the same queries with the same error, without a Flatpak.
  describe 'as a Flatpak reaches it' do
    TRACKER = 'http://tracker.api.gnome.org/ontology/v3/tracker#'

    # Runs the block with every query confined to +graphs+.
    def granted(*graphs)
      constraint = "CONSTRAINT GRAPH #{graphs.join(', ')}\n"
      original = Pikuri::Subprocess.method(:spawn)
      Pikuri::Subprocess.define_singleton_method(:spawn) do |*argv, **opts|
        original.call(*argv[0..-2], constraint + argv.last, **opts)
      end
      yield
    ensure
      Pikuri::Subprocess.define_singleton_method(:spawn, original)
    end

    it 'answers every query, given the two graphs it reads and the unnamed one' do
      path = "#{@index.corpus}/alpha/a.txt"
      query = Pikuri::Fileindex::Query.parse('mouse walrus zebra')
      ask = lambda do
        [described_class.search(query: query, limit: 25, folders: [@index.corpus]),
         described_class.paths(query: query, folders: [@index.corpus]).sort,
         described_class.read_text(path),
         described_class.unavailable_reason(folders: [@index.corpus])]
      end
      outside = ask.call
      assert_equal 5, outside.first.size
      granted("<#{TRACKER}Documents>", "<#{TRACKER}FileSystem>", 'DEFAULT') { assert_equal outside, ask.call }
    end

    it 'fails loudly without the unnamed graph, a read included' do
      granted("<#{TRACKER}Documents>", "<#{TRACKER}FileSystem>") do
        [-> { search('zebra') }, -> { described_class.read_text("#{@index.corpus}/alpha/a.txt") }].each do |query|
          err = assert_raises(Pikuri::Fileindex::LocalSearch::CommandError, &query)
          assert_includes err.message, "Access to graph is disallowed 'DEFAULT'"
        end
      end
    end
  end
end

RSpec.describe Pikuri::Fileindex::LocalSearch, 'against an empty private index' do
  before(:all) { @index = PrivateLocalSearch.new({}).start if PrivateLocalSearch.usable? }
  after(:all) { @index&.stop }
  before { skip 'no localsearch-3 / dbus-daemon / tinysparql on this host' unless @index }

  it 'is not ready, though the index answers' do
    assert_includes described_class.unavailable_reason(folders: [@index.corpus]),
                    "nothing under #{@index.corpus} is indexed"
  end
end
