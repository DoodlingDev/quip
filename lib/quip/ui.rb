# frozen_string_literal: true

require "io/console"
require "cli/ui"
require "time"
require "date"
require "zlib"

require_relative "slack_client"
require_relative "store"
require_relative "version"

module Quip
  class UI
    SIDEBAR_WIDTH = 28
    PAGE = 10
    PREFETCH_WINDOW = 3
    INPUT_POLL = 0.1
    FETCH_IDLE_SLEEP = 0.1
    FETCH_THROTTLE = 0.2
    RETRY_BACKOFF = 10.0
    TYPEAHEAD_MENU_LIMIT = 8
    # A trigger (@, :, #) only fires at the start of a word, so "10:30"
    # and "issue#123" don't open menus.
    TYPEAHEAD_RE = /(?:\A|\s)([@:#])(\S*)\z/
    TYPEAHEAD_NOUNS = { "@" => "users", "#" => "channels", ":" => "emoji" }.freeze
    NAMED_CHANNEL_KINDS = %w[public private].freeze

    RESET = "\e[0m"
    BOLD = "1"
    DIM = "2"
    ANSI = /\e\[[0-9;]*m/

    PALETTE = [33, 36, 32, 35, 34, 31, 93, 96, 92, 95, 94, 91].freeze
    CODE_STYLE = "33;48;5;236"
    EMOJI_RE = /:[\w+-]+:/
    GLYPHS = { "public" => "#", "private" => "#", "dm" => "@", "mpim" => "@" }.freeze

    attr_writer :realtime_state

    def initialize(client:, store:, me: nil, config: nil, state: nil)
      @client = client
      @store = store
      @me = me
      @config = config
      @state = state
      @realtime_state = nil
      @sidebar_mode = config && !config.pinned_ids.empty? ? :pinned : :all
      @visible = refresh_sidebar_list("")
      @selected = 0
      @selected_id = nil
      @list_offset = 0
      @filter = ""
      @mode = :list
      @compose = ""
      @compose_in_thread = false
      @typeahead_cursor = 0
      @prompt_action = nil
      @prompt_channel = nil
      @prompt_input = ""
      @scroll = 0
      @status = nil
      @running = true
      @dirty = true
      @focus = :sidebar
      @msg_cursor = nil
      @thread = nil
      @link_cursor = 0
      @fetch_errors = {}
      @fetching = true
      @throttle_until = 0.0
      @fetch_thread = nil
      @seen_scanned = false
      @scan_targets = nil
      @scan_set = {}
    end

    def run
      start_fetcher
      sync_read_state
      $stdin.raw do
        $stdout.write("\e[?1049h\e[?25l\e[2J")
        begin
          while @running
            if @dirty
              @dirty = false
              render
            end
            if $stdin.wait_readable(INPUT_POLL)
              key = read_key
              break if key.nil? || key == :quit

              handle(key)
              @dirty = true
            end
          end
        rescue Interrupt
          nil
        end
      end
    ensure
      @fetching = false
      @fetch_thread&.join(0.5)
      begin
        @fetch_thread&.kill
      rescue ThreadError
        nil
      end
      begin
        @state&.save
      rescue StandardError
        nil
      end
      $stdout.write("\e[?1049l\e[?25h")
      $stdout.flush
    end

    def mark_dirty
      @dirty = true
    end

    def handle_realtime_event(event)
      @store.ingest_event(event)
      if event.is_a?(Hash) && event["type"] == "message"
        id = event["channel"]
        ts = event["ts"].to_f
        if id && ts.positive? && @config&.pinned?(id)
          if current_channel&.id == id
            @state&.mark(id, event["ts"]) if @store.cached?(id)
          else
            @store.mark_unread(id, ts)
            refresh_sidebar_preserving_selection
          end
        end
      end
      @dirty = true
    end

    def preload
      ch = current_channel
      return if ch.nil?

      @store.history(ch.id)
    rescue StandardError => e
      @fetch_errors[ch.id] = e.message
    end

    private

    # --- input ---

    def read_key
      ch = $stdin.getch
      case ch
      when "\r", "\n" then :enter
      when "\t" then :tab
      when "\x7f", "\b" then :backspace
      when "\x03" then :quit
      when "\e" then read_csi
      else ch
      end
    end

    def read_csi
      return :esc unless $stdin.wait_readable(0.05)

      seq = +""
      while $stdin.wait_readable(0.05) && seq.length < 8
        c = $stdin.getch
        break if c.nil?

        seq << c
        break if seq.match?(/[A-Za-z~]/)
      end

      seq = seq.sub(/\A\[/, "")
      case seq
      when "A" then :up
      when "B" then :down
      when "C" then :right
      when "D" then :left
      when "5~" then :pageup
      when "6~" then :pagedown
      when "H" then :home
      when "F" then :end
      else :esc
      end
    end

    def printable?(key)
      key.is_a?(String) && !key.empty? && key.length <= 8 && key.each_char.all? { |c| c.ord >= 32 }
    end

    def handle(key)
      case @mode
      when :list then list_key(key)
      when :filter then filter_key(key)
      when :compose then compose_key(key)
      when :thread then thread_key(key)
      when :prompt then prompt_key(key)
      when :link then link_key(key)
      end
    end

    def list_key(key)
      @status = nil
      case key
      when :up, "k" then move_focus(-1)
      when :down, "j" then move_focus(1)
      when :tab, "l" then toggle_focus
      when :pageup then @scroll += PAGE
      when :pagedown then @scroll -= PAGE
      when :home then @scroll = 100_000
      when :end then @scroll = 0
      when "i", :enter then start_compose
      when "/" then @filter = ""; apply_filter; @mode = :filter
      when "t" then open_thread
      when "o" then open_links
      when "r" then reload_channel
      when "q", "\x04" then @running = false
      when :esc then unfocus_messages
      when "A" then toggle_sidebar_mode
      when "a" then @sidebar_mode == :all ? start_prompt(:pin) : toggle_sidebar_mode
      when "x" then unpin_selected
      when "g" then start_prompt(:regroup)
      end
    end

    def prompt_key(key)
      case key
      when :enter then confirm_prompt
      when :esc then @mode = :list
      when :backspace then @prompt_input = @prompt_input[0..-2].to_s
      else
        @prompt_input += key if printable?(key)
      end
    end

    def thread_key(key)
      case key
      when :esc, "q" then close_thread
      when :pageup then @scroll += PAGE
      when :pagedown then @scroll -= PAGE
      when :home then @scroll = 100_000
      when :end then @scroll = 0
      when "i", :enter then start_compose(thread: true)
      end
    end

    def link_key(key)
      case key
      when :esc, "q" then @mode = :list
      when :up, "k" then @link_cursor = [@link_cursor - 1, 0].max
      when :down, "j" then @link_cursor = [@link_cursor + 1, [focused_message_links.length - 1, 0].max].min
      when :enter, "o" then open_selected_link
      end
    end

    def filter_key(key)
      case key
      when :enter then @mode = :list
      when :esc
        @filter = ""
        apply_filter
        @mode = :list
      when :backspace
        @filter = @filter[0..-2].to_s
        apply_filter
      else
        if printable?(key)
          @filter += key
          apply_filter
        end
      end
    end

    def compose_key(key)
      case key
      when :enter
        if typeahead_menu_active?
          complete_typeahead
        else
          send_compose
        end
      when :tab
        complete_typeahead if typeahead_menu_active?
      when :up then move_typeahead_cursor(-1)
      when :down then move_typeahead_cursor(1)
      when :esc then @mode = :list
      when :backspace
        @compose = @compose[0..-2].to_s
        @typeahead_cursor = 0
      else
        if printable?(key)
          @compose += key
          @typeahead_cursor = 0
        end
      end
    end

    # --- typeahead: @ users, # channels, : emoji ---

    def typeahead
      m = TYPEAHEAD_RE.match(@compose)
      return nil if m.nil?

      trigger = m[1]
      query = m[2]
      # A complete :shortcode: (closing colon typed) closes the menu.
      return nil if trigger == ":" && query.end_with?(":")

      { trigger: trigger, query: query, start: m.begin(1) }
    end

    def typeahead_menu_active?
      !typeahead.nil?
    end

    def typeahead_names
      ta = typeahead
      return [] if ta.nil?

      case ta[:trigger]
      when "@" then @store.users.values
      when "#" then @store.channels.select { |c| NAMED_CHANNEL_KINDS.include?(c.kind) }.map(&:label)
      when ":" then @store.emoji_names
      end
    end

    def typeahead_matches
      ta = typeahead
      return [] if ta.nil?

      ql = ta[:query].downcase
      typeahead_names
        .select { |name| name.to_s.downcase.include?(ql) }
        .sort_by { |name| [name.to_s.downcase.start_with?(ql) ? 0 : 1, name.to_s.downcase] }
        .first(TYPEAHEAD_MENU_LIMIT)
        .map { |name| { name: name.to_s } }
    end

    def move_typeahead_cursor(delta)
      return unless typeahead_menu_active?

      count = typeahead_matches.length
      return if count.zero?

      @typeahead_cursor = (@typeahead_cursor + delta).clamp(0, count - 1)
    end

    def complete_typeahead
      ta = typeahead
      match = typeahead_matches[@typeahead_cursor]
      return if ta.nil? || match.nil?

      inserted =
        case ta[:trigger]
        when "@" then "@#{match[:name]}"
        when "#" then "##{match[:name]}"
        when ":" then ":#{match[:name]}:"
        end
      @compose = +"#{@compose[0...ta[:start]]}#{inserted} "
      @typeahead_cursor = 0
    end

    def typeahead_menu_lines(cols)
      return [] unless @mode == :compose

      ta = typeahead
      return [] if ta.nil?

      matches = typeahead_matches
      width = [24, cols - SIDEBAR_WIDTH - 3].min
      lines = [colorize("  #{ta[:trigger]}#{ta[:query]}", DIM)]
      if matches.empty?
        placeholder =
          if ta[:trigger] == ":" && @store.emoji_error
            "emoji unavailable"
          else
            "no #{TYPEAHEAD_NOUNS.fetch(ta[:trigger], "entries")} match"
          end
        lines << colorize("  #{placeholder}", DIM)
      else
        matches.each_with_index do |match, i|
          text = "  #{match[:name]}"
          lines << (i == @typeahead_cursor ? colorize(fit(text, width), "7;1") : fit(text, width))
        end
      end
      lines.map { |l| fit(l, cols) }
    end

    # --- actions ---

    def move_selection(delta)
      return if @visible.empty?

      @selected = (@selected + delta).clamp(0, @visible.length - 1)
      @selected_id = @visible[@selected]&.id
      @scroll = 0
      sync_read_state
    end

    def move_focus(delta)
      if @focus == :messages
        move_msg_cursor(delta)
      else
        move_selection(delta)
      end
    end

    def toggle_focus
      if @focus == :sidebar
        @focus = :messages
        count = message_count
        @msg_cursor = count.to_i.positive? ? count - 1 : nil
      else
        @focus = :sidebar
        @msg_cursor = nil
      end
      @scroll = 0
    end

    def unfocus_messages
      return unless @focus == :messages

      @focus = :sidebar
      @msg_cursor = nil
      @scroll = 0
    end

    def move_msg_cursor(delta)
      count = message_count
      return if count.nil? || count.zero?

      @msg_cursor = ((@msg_cursor || 0) + delta).clamp(0, count - 1)
      ensure_cursor_visible
    end

    def message_count
      ch = current_channel
      return nil if ch.nil? || !@store.cached?(ch.id)

      @store.history(ch.id).size
    end

    def open_thread
      return unless @focus == :messages

      ch = current_channel
      return if ch.nil? || @msg_cursor.nil? || !@store.cached?(ch.id)

      msg = @store.history(ch.id)[@msg_cursor]
      return if msg.nil?

      ts = msg[:thread_ts] || msg[:ts]
      begin
        @store.thread(ch.id, ts)
        @thread = { channel_id: ch.id, ts: ts }
        @mode = :thread
        @scroll = 0
        @status = nil
      rescue StandardError => e
        @status = ["thread failed: #{e.message}", true]
      end
    end

    def close_thread
      @mode = :list
      @thread = nil
      @scroll = 0
    end

    def focused_message_links
      ch = current_channel
      return [] if ch.nil? || @msg_cursor.nil? || !@store.cached?(ch.id)

      msg = @store.history(ch.id)[@msg_cursor]
      (msg && msg[:links]) || []
    end

    def open_links
      return unless @focus == :messages

      links = focused_message_links
      if links.empty?
        @status = ["no links in this message", false]
      elsif links.length == 1
        open_link(links.first[:url])
      else
        @link_cursor = 0
        @mode = :link
        @status = nil
      end
    end

    def open_selected_link
      links = focused_message_links
      @mode = :list
      return if links.empty?

      open_link(links[@link_cursor.to_i][:url])
    end

    def open_link(url)
      @status = ["opening #{url}", false]
      begin
        pid = Process.spawn(*browser_command(url), in: "/dev/null", out: "/dev/null", err: "/dev/null")
        Process.detach(pid)
      rescue StandardError => e
        @status = ["open failed: #{e.message}", true]
      end
    end

    def browser_command(url, platform = RUBY_PLATFORM)
      platform.to_s.include?("darwin") ? ["open", url] : ["xdg-open", url]
    end

    def start_compose(thread: false)
      @compose_in_thread = thread
      @typeahead_cursor = 0
      @mode = :compose
    end

    def apply_filter
      unfocus_messages
      @visible = refresh_sidebar_list(@filter)
      @selected = 0
      @selected_id = @visible.first&.id
      @list_offset = 0
    end

    def refresh_sidebar_list(query)
      if @sidebar_mode == :pinned && @config
        q = query.to_s.strip.downcase
        pinned_sections.flat_map do |section|
          channels = q.empty? ? section[:channels] : section[:channels].select { |c| c.label.downcase.include?(q) }
          sort_unread_first(channels)
        end
      else
        @store.filter(query)
      end
    end

    def refresh_sidebar_preserving_selection
      id = current_channel&.id
      @visible = refresh_sidebar_list(@filter)
      idx = id && @visible.index { |c| c.id == id }
      @selected = idx || 0
      @selected_id = @visible[@selected]&.id
    end

    def pinned_sections
      return [] if @config.nil?

      by_id = @store.channel_by_id
      sections = []
      ungrouped = @config.ungrouped.filter_map { |entry| @config.resolve(entry, by_id) }
      sections << { name: nil, channels: ungrouped } unless ungrouped.empty?
      @config.groups.each do |group|
        channels = group["channels"].filter_map { |entry| @config.resolve(entry, by_id) }
        sections << { name: group["name"], channels: channels }
      end
      sections
    end

    def toggle_sidebar_mode
      @sidebar_mode = @sidebar_mode == :pinned ? :all : :pinned
      apply_filter
    end

    def start_prompt(action)
      ch = current_channel
      if action == :regroup
        return if ch.nil? || @config.nil? || !@config.pinned?(ch.id)

        @prompt_input = @config.group_name_for(ch.id).to_s
      end
      @prompt_action = action
      @prompt_channel = ch
      @prompt_input = "" if action == :pin
      @mode = :prompt
    end

    def confirm_prompt
      ch = @prompt_channel
      name = @prompt_input.strip
      @mode = :list
      case @prompt_action
      when :pin
        return if ch.nil? || @config.nil?

        @config.pin(ch.id, name.empty? ? nil : name)
        @sidebar_mode = :pinned
        @status = [name.empty? ? "pinned #{ch.label}" : "pinned #{ch.label} to #{name}", false]
      when :regroup
        return if ch.nil? || @config.nil?

        @config.regroup(ch.id, name.empty? ? nil : name)
        @status = [name.empty? ? "removed #{ch.label} from its group" : "moved #{ch.label} to #{name}", false]
      end
      @config.save
      apply_filter
    rescue StandardError => e
      @status = ["config failed: #{e.message}", true]
    end

    def unpin_selected
      ch = current_channel
      return if ch.nil? || @config.nil? || !@config.pinned?(ch.id)

      @config.unpin(ch.id)
      @config.save
      @status = ["unpinned #{ch.label}", false]
      apply_filter
    end

    def sync_read_state
      ch = current_channel
      return if ch.nil? || @config.nil? || !@config.pinned?(ch.id)

      was_unread = @store.unread?(ch.id)
      @store.mark_read(ch.id)
      changed = false
      if @store.cached?(ch.id)
        latest = @store.latest_ts(ch.id)
        changed = @state.mark(ch.id, latest.to_s) if latest && @state
      end
      @state.save if (was_unread || changed) && @state
      refresh_sidebar_preserving_selection if was_unread
    rescue StandardError
      nil
    end

    def reload_channel
      ch = current_channel
      return if ch.nil?

      unfocus_messages
      @store.uncache(ch.id)
      @fetch_errors.delete(ch.id)
      @scroll = 0
      @status = ["reloading #{ch.label}", false]
    end

    def send_compose
      text = @compose.strip
      ch = current_channel
      thread = @compose_in_thread ? @thread : nil
      @compose = ""
      @typeahead_cursor = 0
      @mode = thread ? :thread : :list
      @compose_in_thread = false
      return if text.empty? || ch.nil?

      label = thread ? "#{ch.label} · thread" : ch.label
      @status = ["posting to #{label}…", false]
      render
      begin
        @client.post(channel: ch.id, text: text, thread_ts: thread && thread[:ts])
        if thread
          @store.refresh_thread(thread[:channel_id], thread[:ts])
        else
          @store.refresh(ch.id)
        end
        @scroll = 0
        @status = ["posted to #{label}", false]
      rescue StandardError => e
        @status = ["post failed: #{e.message}", true]
      end
    end

    def ensure_cursor_visible
      ch = current_channel
      return if ch.nil? || @msg_cursor.nil? || !@store.cached?(ch.id)

      height, width = message_geometry
      msgs = @store.history(ch.id)
      lines, starts = wrap_messages(msgs, width, gutter: true, cursor: @msg_cursor)
      return if starts.empty?

      start = starts[@msg_cursor] || 0
      finish = (starts[@msg_cursor + 1] || lines.length) - 1
      lo = [lines.length - height - start, 0].max
      hi = [lines.length - 1 - finish, 0].max
      @scroll = lo if @scroll < lo
      @scroll = hi if @scroll > hi
    end

    def message_geometry
      rows, cols = size
      body_h = [rows - 3, 1].max
      [[body_h - 1, 1].max, cols - SIDEBAR_WIDTH - 3]
    end

    def current_channel
      ch = @visible[@selected]
      return ch if ch.nil? || @selected_id.nil? || ch.id == @selected_id

      idx = @visible.index { |c| c.id == @selected_id }
      return ch if idx.nil?

      @selected = idx
      @visible[idx]
    end

    def start_fetcher
      thr = Thread.new do
        while @fetching
          now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          if now < @throttle_until
            sleep(@throttle_until - now)
            next
          end

          if !@seen_scanned && (id = next_scan_target)
            begin
              scan_channel(id)
              sleep FETCH_THROTTLE
            rescue SlackClient::RateLimitError
              @throttle_until = Process.clock_gettime(Process::CLOCK_MONOTONIC) + RETRY_BACKOFF
            rescue StandardError
              nil
            end
            @scan_set[id] = true
            @dirty = true
            next
          end
          @seen_scanned = true

          id = next_fetch_target
          if id.nil?
            sleep FETCH_IDLE_SLEEP
            next
          end

          begin
            @store.history(id)
            sync_seen_if_selected(id)
            sleep FETCH_THROTTLE
          rescue SlackClient::RateLimitError
            @throttle_until = Process.clock_gettime(Process::CLOCK_MONOTONIC) + RETRY_BACKOFF
          rescue StandardError => e
            @fetch_errors[id] = e.message
          end
          @dirty = true
        end
      end
      @fetch_thread = thr
    end

    def next_scan_target
      return nil if @config.nil?

      @scan_targets ||= pinned_sections.flat_map { |s| s[:channels] }.map(&:id)
      @scan_targets.find { |id| !@scan_set.key?(id) }
    end

    def scan_channel(id)
      latest = @store.cached?(id) ? @store.latest_ts(id) : @store.peek_latest_ts(id)
      return if latest.nil?

      seen = @state&.seen(id)
      if seen.nil?
        @state&.mark(id, latest.to_s)
      elsif latest > seen.to_f
        @store.mark_unread(id, latest)
        refresh_sidebar_preserving_selection
      end
    end

    def sync_seen_if_selected(id)
      sync_read_state if current_channel&.id == id
    end

    def next_fetch_target
      ch = current_channel
      return nil if ch.nil?

      candidates = [ch]
      (1..PREFETCH_WINDOW).each do |i|
        candidates << @visible[@selected + i]
        candidates << @visible[@selected - i]
      end
      candidates.find { |c| c && !@store.cached?(c.id) && !@fetch_errors.key?(c.id) }&.id
    end

    # --- rendering ---

    def size
      rows, cols = begin
        IO.console&.winsize
      end
      rows = 24 if rows.nil? || rows < 8
      cols = 80 if cols.nil? || cols < 40
      [rows, cols]
    rescue StandardError
      [24, 80]
    end

    def render
      rows, cols = size
      lines = build_frame(rows, cols)
      out = +"\e[H"
      out << lines.join("\r\n")
      out << "\e[0J"
      out << cursor_escape(rows)
      $stdout.write(out)
      $stdout.flush
    end

    def build_frame(rows, cols)
      menu = typeahead_menu_lines(cols)
      body_h = [rows - 3 - menu.length, 1].max
      [
        title_line,
        *body_block(body_h, cols),
        *menu,
        fit(input_line, cols),
        fit(status_line, cols),
      ]
    end

    def title_line
      who = @me ? "#{@me["user"]} @ #{@me["team"]}" : "quip"
      base = "#{colorize("quip v#{Quip::VERSION}", BOLD)}  #{colorize(who, DIM)}"
      live = case @realtime_state
      when :connected then "  " + colorize("● live", 32)
      when :disconnected then "  " + colorize("○ reconnecting", 33)
      else ""
      end
      base + live
    end

    def body_block(height, cols)
      msg_w = cols - SIDEBAR_WIDTH - 3
      sidebar = sidebar_lines(height)
      header = pane_header(msg_w)
      messages = pane_message_lines([height - 1, 1].max, msg_w)

      (0...height).map do |i|
        left = sidebar[i] || ""
        right = i.zero? ? header : (messages[i - 1] || "")
        "#{fit(left, SIDEBAR_WIDTH)} #{colorize("│", 90)} #{fit(right, msg_w)}"
      end
    end

    def sidebar_lines(height)
      lines = [sidebar_header]
      entries = sidebar_entries
      if entries.empty?
        if @sidebar_mode == :pinned && @filter.empty?
          lines << colorize("no pinned channels", DIM)
          lines << colorize("A browse · a pin", DIM)
        elsif !@filter.empty?
          lines << colorize("no matches", DIM)
        end
        return lines
      end

      selected_id = current_channel&.id
      sel = entries.index { |e| e[:kind] == :channel && e[:channel]&.id == selected_id } || 0
      window = windowed_entries(entries, [height - 1, 0].max, sel)
      window.each do |entry|
        lines <<
          if entry[:kind] == :header
            group_entry(entry[:name])
          else
            channel_entry(entry[:channel], entry[:channel]&.id == selected_id)
          end
      end
      lines
    end

    def sidebar_entries
      return @visible.map { |ch| { kind: :channel, channel: ch } } if @sidebar_mode == :all || @config.nil?

      entries = []
      pinned_sections.each do |section|
        ids = section[:channels].map(&:id)
        members = @visible.select { |ch| ids.include?(ch.id) }
        next if members.empty? && !@filter.empty?

        entries << { kind: :header, name: section[:name] } if section[:name]
        members.each { |ch| entries << { kind: :channel, channel: ch } }
      end
      entries
    end

    def sort_unread_first(channels)
      channels.each_with_index.sort_by do |ch, i|
        if @store.unread?(ch.id)
          [0, -(@store.unread_since(ch.id) || 0), i]
        else
          [1, 0, i]
        end
      end.map(&:first)
    end

    def windowed_entries(entries, count, sel)
      return [] if count.zero? || entries.empty?

      @list_offset = sel - count + 1 if sel >= @list_offset + count
      @list_offset = sel if sel < @list_offset
      @list_offset = 0 if @list_offset < 0
      entries[@list_offset, count] || []
    end

    def sidebar_header
      if !@filter.empty?
        colorize("filter: #{@filter}", 33)
      elsif @sidebar_mode == :pinned
        colorize("pinned (#{@visible.size})", DIM)
      else
        colorize("channels (#{@visible.size})", DIM)
      end
    end

    def group_entry(name)
      text = "── #{name} "
      fill = "─" * [SIDEBAR_WIDTH - visible_width(text), 0].max
      colorize("#{text}#{fill}", DIM)
    end

    def channel_entry(ch, selected)
      return fit("", SIDEBAR_WIDTH) if ch.nil?

      glyph = GLYPHS.fetch(ch.kind, "•")
      if @store.unread?(ch.id)
        text = "#{colorize("●", 32)} #{glyph} #{colorize(ch.label, BOLD)}"
      else
        text = "#{glyph} #{ch.label}"
      end
      if selected
        colorize(fit(text, SIDEBAR_WIDTH), "7;1")
      else
        fit(text, SIDEBAR_WIDTH)
      end
    end

    def pane_header(msg_w)
      return fit(colorize("↳ thread", BOLD), msg_w) if thread_context?

      ch = current_channel
      return fit(colorize("no channel", DIM), msg_w) if ch.nil?

      header = colorize("#{GLYPHS.fetch(ch.kind, "•")} #{ch.label}", BOLD)
      if @focus == :messages
        count = message_count
        header += colorize("   msg #{@msg_cursor.to_i + 1}/#{count}", DIM) if count.to_i.positive?
      end
      fit(header, msg_w)
    end

    def pane_message_lines(height, width)
      return link_picker_lines(height, width) if @mode == :link

      thread_context? ? thread_lines(height, width) : channel_lines(height, width)
    end

    def link_picker_lines(height, width)
      links = focused_message_links
      return [colorize("no links to show", DIM)] if links.empty?

      lines = [colorize("links in this message:", DIM), ""]
      links.each_with_index do |link, i|
        text = "#{i + 1}. #{link[:label]}"
        text += "  #{colorize(link[:url], DIM)}" if link[:label] != link[:url]
        lines <<
          if i == @link_cursor
            colorize(fit("  #{text}", width), "7;1")
          else
            fit("  #{text}", width)
          end
      end
      lines
    end

    def thread_context?
      @mode == :thread || (@mode == :compose && @compose_in_thread)
    end

    def channel_lines(height, width)
      ch = current_channel
      return [colorize("select a channel", DIM)] if ch.nil?
      return [colorize("failed to load: #{@fetch_errors[ch.id]}", 31)] if @fetch_errors[ch.id]
      return [colorize("loading…", DIM)] unless @store.cached?(ch.id)

      msgs = @store.history(ch.id)
      return [colorize("no messages yet — say hi!", DIM)] if msgs.empty?

      # Gutter column always reserved so toggling focus doesn't shift text;
      # the ▸ marker itself only shows when messages have focus.
      scroll_window(msgs, height, width, gutter: true, cursor: @focus == :messages ? @msg_cursor : nil)
    end

    def thread_lines(height, width)
      return [colorize("no thread open", DIM)] if @thread.nil?

      msgs = @store.thread(@thread[:channel_id], @thread[:ts])
      return [colorize("no messages in thread", DIM)] if msgs.empty?

      # Same persistent gutter as the channel view, so entering/exiting a
      # thread doesn't shift the text.
      scroll_window(msgs, height, width, gutter: true)
    end

    def scroll_window(msgs, height, width, gutter: false, cursor: nil)
      lines, = wrap_messages(msgs, width, gutter: gutter, cursor: cursor)
      @scroll = @scroll.clamp(0, [lines.length - height, 0].max)
      if @scroll.zero?
        lines.last(height)
      else
        lines[0...(lines.length - @scroll)].last(height)
      end
    end

    def wrap_messages(msgs, width, gutter: false, cursor: nil)
      lines = []
      starts = []
      last_day = nil
      gw = gutter ? 2 : 0
      msgs.each_with_index do |m, idx|
        t = Time.at(m[:ts].to_f)
        if t.to_date != last_day
          lines << fit("#{gutter ? "  " : ""}#{date_separator(t, width - gw)}", width)
          last_day = t.to_date
        end
        starts << lines.length
        lines.concat(message_lines(m, t, width, gutter: gutter, cursor: gutter && idx == cursor))
      end
      [lines, starts]
    end

    def date_separator(t, width)
      text = "── #{t.strftime("%A, %B")} #{t.day} "
      fill = "─" * [width - visible_width(text), 0].max
      fit(colorize("#{text}#{fill}", 90), width)
    end

    def message_lines(m, t, width, gutter: false, cursor: false)
      mark = gutter ? (cursor ? "▸ " : "  ") : ""
      content_width = width - mark.length

      prefix = "#{t.strftime("%H:%M")}  "
      author = m[:author].to_s
      text = render_message_text(m[:text].to_s, m[:links], m[:mentions])

      if text.empty?
        line = "#{prefix}#{colorize(author, author_color(m[:user]))} #{colorize("[#{m[:subtype] || "message"}]", DIM)}"
        return [fit("#{mark}#{line}", width)]
      end

      head = prefix.length + author.length + 2
      body_w = [content_width - head, 10].max
      indent = " " * head
      authored = "#{prefix}#{colorize(author, author_color(m[:user]))}: "

      lines = []
      first_line = true
      text.split("\n", -1).each do |segment|
        parts = ::CLI::UI::Wrap.new(segment).wrap(body_w).split("\n", -1)
        parts.shift if parts.first.to_s.empty? && !segment.empty?
        parts = [""] if parts.empty?
        parts.each do |w|
          lines << (first_line ? authored + w : indent + w)
          first_line = false
        end
      end

      replies = thread_suffix(m)
      lines << (" " * prefix.length + replies) unless replies.empty?

      reactions = reactions_line(m)
      unless reactions.empty?
        reaction_indent = " " * prefix.length
        reaction_w = [content_width - prefix.length, 10].max
        ::CLI::UI::Wrap.new(reactions).wrap(reaction_w).split("\n", -1).each do |w|
          lines << reaction_indent + w
        end
      end

      lines.map { |l| fit("#{mark}#{l}", width) }
    end

    def reactions_line(m)
      reactions = m[:reactions]
      return "" if reactions.nil? || reactions.empty?

      reactions.map { |name, count| "#{colorize(":#{name}:", emoji_color(name))} #{count}" }.join("  ")
    end

    def colorize_links(text, links)
      out = text.gsub(Store::BARE_URL_RE) do |u|
        clean = Store.clean_url(u)
        suffix = u[clean.length..].to_s
        "#{colorize(clean, 34)}#{suffix}"
      end
      (links || []).each do |link|
        label = link[:label].to_s
        next if label.empty? || label == link[:url]

        idx = out.index(label)
        next if idx.nil?

        out = +"" << out[0...idx] << colorize(label, 34) << out[(idx + label.length)..].to_s
      end
      out
    end

    def render_message_text(text, links, mentions = nil)
      pattern = /(#{Regexp.escape(Store::CODE_START)}[\s\S]*?#{Regexp.escape(Store::CODE_END)})/
      text.split(pattern, -1).each_with_index.map do |part, i|
        if i.odd?
          part[1...-1].split("\n", -1).map { |line| colorize(line, CODE_STYLE) }.join("\n")
        else
          colorize_emoji(colorize_links(colorize_mentions(part, mentions), links))
        end
      end.join
    end

    def colorize_mentions(text, mentions)
      return text if mentions.nil? || mentions.empty?

      out = +""
      pos = 0
      mentions.each do |mention|
        needle = "@#{mention[:name]}"
        idx = pos
        while (idx = text.index(needle, idx))
          prev = idx.zero? ? nil : text[idx - 1]
          nxt = text[idx + needle.length]
          break if (prev && prev.match?(/\w/)) || (nxt && nxt.match?(/\w/))

          out << text[pos...idx] << colorize(needle, author_color(mention[:id]))
          pos = idx + needle.length
          idx = pos
        end
      end
      out << text[pos..].to_s
      out
    end

    def colorize_emoji(text)
      text.gsub(EMOJI_RE) { |emoji| colorize(emoji, emoji_color(emoji[1...-1])) }
    end

    def thread_suffix(m)
      count = m[:reply_count].to_i
      return "" if count.zero?

      "↳ #{count} #{count == 1 ? "reply" : "replies"}"
    end

    def author_color(user_id)
      return 90 if user_id.nil?

      PALETTE[Zlib.crc32(user_id) % PALETTE.size]
    end

    def emoji_color(name)
      PALETTE[Zlib.crc32(name) % PALETTE.size]
    end

    def input_line
      case @mode
      when :compose then "> #{@compose}"
      when :filter then "/ #{@filter}"
      when :prompt then "#{prompt_label}: #{@prompt_input}"
      when :thread then colorize("PgUp/PgDn scroll · i reply in thread · q/Esc back", DIM)
      when :link then colorize("j/k select · Enter open in browser · Esc cancel", DIM)
      else
        if @focus == :messages
          colorize("j/k message · t thread · o links · Tab/Esc sidebar · i compose · q quit", DIM)
        elsif @sidebar_mode == :pinned
          colorize("j/k select · A browse all · a pin · x unpin · g group · i compose · / filter · q quit", DIM)
        else
          colorize("j/k select · A pinned only · a pin selected · i compose · / filter · q quit", DIM)
        end
      end
    end

    def prompt_label
      @prompt_action == :pin ? "pin to group (empty = none)" : "move to group (empty = ungroup)"
    end

    def status_line
      return "" if @status.nil?

      text, error = @status
      colorize("#{error ? "✗" : "✓"} #{text}", error ? 31 : 32)
    end

    def cursor_escape(rows)
      return "\e[?25l" if [:list, :thread, :link].include?(@mode)

      col = cursor_col + 1
      "\e[#{rows - 1};#{col}H\e[?25h"
    end

    def cursor_col
      case @mode
      when :compose then 2 + visible_width(@compose)
      when :filter then 2 + visible_width(@filter)
      when :prompt then visible_width(prompt_label) + 2 + visible_width(@prompt_input)
      else 0
      end
    end

    # --- text helpers ---

    def colorize(text, code)
      "#{?\e}[#{Array(code).join(";")}m#{text}#{RESET}"
    end

    def visible_width(s)
      s.gsub(ANSI, "").length
    end

    def fit(s, width)
      return s if width <= 0

      w = visible_width(s)
      return truncate_visible(s, width) + RESET if w > width

      s + " " * (width - w)
    end

    def truncate_visible(s, width)
      out = +""
      vis = 0
      i = 0
      while i < s.length && vis < width
        if s[i] == "\e"
          j = s.index(?m, i) || i
          out << s[i..j]
          i = j + 1
        else
          out << s[i]
          vis += 1
          i += 1
        end
      end
      out
    end
  end
end