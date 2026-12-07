# frozen_string_literal: true

require "io/console"
require "cli/ui"
require "time"
require "date"

require_relative "slack_client"
require_relative "version"

module Slork
  class UI
    SIDEBAR_WIDTH = 28
    PAGE = 10
    PREFETCH_WINDOW = 3
    INPUT_POLL = 0.1
    FETCH_IDLE_SLEEP = 0.1
    FETCH_THROTTLE = 0.2
    RETRY_BACKOFF = 10.0

    RESET = "\e[0m"
    BOLD = "\e[1m"
    DIM = "\e[2m"
    ANSI = /\e\[[0-9;]*m/

    PALETTE = [33, 36, 32, 35, 34, 31, 93, 96, 92, 95, 94, 91].freeze
    GLYPHS = { "public" => "#", "private" => "#", "dm" => "@", "mpim" => "@" }.freeze
    HINTS = "up/down select · PgUp/PgDn scroll · i compose · / filter · r reload · q quit"

    attr_writer :realtime_state

    def initialize(client:, store:, me: nil)
      @client = client
      @store = store
      @me = me
      @realtime_state = nil
      @visible = store.channels
      @selected = 0
      @list_offset = 0
      @filter = ""
      @mode = :list
      @compose = ""
      @compose_in_thread = false
      @scroll = 0
      @status = nil
      @running = true
      @dirty = true
      @focus = :sidebar
      @msg_cursor = nil
      @thread = nil
      @fetch_errors = {}
      @fetching = true
      @throttle_until = 0.0
      @fetch_thread = nil
    end

    def run
      start_fetcher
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
      $stdout.write("\e[?1049l\e[?25h")
      $stdout.flush
    end

    def mark_dirty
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
      when "/" then @mode = :filter
      when "t" then open_thread
      when "r" then reload_channel
      when "q", "\x04" then @running = false
      when :esc then unfocus_messages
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
      when :enter then send_compose
      when :esc then @mode = :list
      when :backspace then @compose = @compose[0..-2].to_s
      else
        @compose += key if printable?(key)
      end
    end

    # --- actions ---

    def move_selection(delta)
      return if @visible.empty?

      @selected = (@selected + delta).clamp(0, @visible.length - 1)
      @scroll = 0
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

    def start_compose(thread: false)
      @compose_in_thread = thread
      @mode = :compose
    end

    def apply_filter
      unfocus_messages
      @visible = @store.filter(@filter)
      @selected = 0
      @list_offset = 0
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
      @visible[@selected]
    end

    def start_fetcher
      thr = Thread.new do
        while @fetching
          now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          if now < @throttle_until
            sleep(@throttle_until - now)
            next
          end

          id = next_fetch_target
          if id.nil?
            sleep FETCH_IDLE_SLEEP
            next
          end

          begin
            @store.history(id)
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
      body_h = [rows - 3, 1].max
      [
        title_line,
        *body_block(body_h, cols),
        fit(input_line, cols),
        fit(status_line, cols),
      ]
    end

    def title_line
      who = @me ? "#{@me["user"]} @ #{@me["team"]}" : "slork"
      base = "#{colorize("slork v#{Slork::VERSION}", BOLD)}  #{colorize(who, DIM)}"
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
      window = windowed(@visible, [height - 1, 0].max)
      window.each_with_index do |ch, idx|
        lines << channel_entry(ch, @list_offset + idx == @selected)
      end
      lines
    end

    def windowed(entries, count)
      return [] if count.zero? || entries.empty?

      @list_offset = @selected - count + 1 if @selected >= @list_offset + count
      @list_offset = @selected if @selected < @list_offset
      @list_offset = 0 if @list_offset < 0
      entries[@list_offset, count] || []
    end

    def sidebar_header
      if @filter.empty?
        colorize("channels (#{@visible.size})", DIM)
      else
        colorize("filter: #{@filter}", 33)
      end
    end

    def channel_entry(ch, selected)
      text = "#{GLYPHS.fetch(ch.kind, "•")} #{ch.label}"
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
      thread_context? ? thread_lines(height, width) : channel_lines(height, width)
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

      gutter = @focus == :messages
      scroll_window(msgs, height, width, gutter: gutter, cursor: gutter ? @msg_cursor : nil)
    end

    def thread_lines(height, width)
      return [colorize("no thread open", DIM)] if @thread.nil?

      msgs = @store.thread(@thread[:channel_id], @thread[:ts])
      return [colorize("no messages in thread", DIM)] if msgs.empty?

      scroll_window(msgs, height, width)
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
      text = m[:text].to_s

      if text.empty?
        line = "#{prefix}#{colorize(author, author_color(m[:user]))} #{colorize("[#{m[:subtype] || "message"}]", DIM)}"
        return [fit("#{mark}#{line}", width)]
      end

      head = prefix.length + author.length + 2
      body_w = [content_width - head, 10].max
      indent = " " * head
      authored = "#{prefix}#{colorize(author, author_color(m[:user]))}: "
      text = "#{text}#{reactions_suffix(m)}#{thread_suffix(m)}"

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
      lines.map { |l| fit("#{mark}#{l}", width) }
    end

    def reactions_suffix(m)
      reactions = m[:reactions]
      return "" if reactions.nil? || reactions.empty?

      "  " + reactions.map { |name, count| ":#{name}: #{count}" }.join("  ")
    end

    def thread_suffix(m)
      count = m[:reply_count].to_i
      return "" if count.zero?

      "  ↳ #{count} #{count == 1 ? "reply" : "replies"}"
    end

    def author_color(user_id)
      return 90 if user_id.nil?

      PALETTE[user_id.hash % PALETTE.size]
    end

    def input_line
      case @mode
      when :compose then "> #{@compose}"
      when :filter then "/ #{@filter}"
      when :thread then colorize("PgUp/PgDn scroll · i reply in thread · q/Esc back", DIM)
      else
        prefix = @focus == :messages ? "j/k message · t open thread · Tab/Esc sidebar · " : ""
        colorize(prefix + HINTS, DIM)
      end
    end

    def status_line
      return "" if @status.nil?

      text, error = @status
      colorize("#{error ? "✗" : "✓"} #{text}", error ? 31 : 32)
    end

    def cursor_escape(rows)
      return "\e[?25l" if @mode == :list || @mode == :thread

      col = cursor_col + 1
      "\e[#{rows - 1};#{col}H\e[?25h"
    end

    def cursor_col
      case @mode
      when :compose then 2 + visible_width(@compose)
      when :filter then 2 + visible_width(@filter)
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