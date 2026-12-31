# frozen_string_literal: true

# Ruby because it runs inside the app's own runtime: a thin hook. All it does is write down which of the app's files a replayed
# request, or a job of it, ran; what that means is decided by the scan.
#
# Does nothing unless CRUMBTRAIL_FILES_RAN_DIR is set and the app runs on a private copy, which only a scan arranges: watching
# every call makes an app slower. Install: save as config/initializers/crumbtrail_files_ran.rb, beside crumbtrail_identity.rb.
# Needs Ruby 3.2. What a request does in a thread of its own making is not seen.
#
# In the build with a change a check sets CRUMBTRAIL_LINES_RAN_DIR instead: then CrumbtrailLinesRan below writes down which lines of the changed
# files ran, so that the check can name those that nothing recorded runs.
module CrumbtrailFilesRan
  ROOT = "#{Rails.root}/"
  CLASS_OF = Kernel.instance_method(:class)

  class << self
    def during(id)
      CrumbtrailLinesRan.during { of(id) { yield } }
    end

    private

    def of(id)
      dir = ENV["CRUMBTRAIL_FILES_RAN_DIR"].to_s
      return yield if dir.empty? || !CrumbtrailIdentity.copy?

      files = {}
      watch = watcher(files)
      watch.enable(target_thread: Thread.current)
      begin
        yield
      ensure
        watch.disable
        write(dir, id, files.keys) rescue nil # rubocop:disable Style/RescueModifier
      end
    end

    # The file of each method and block that is called, a page's template among them, and the files of the class it is called on:
    # what a class says of itself (its checks, its relations) ran when the app started, and works through methods of Rails.
    def watcher(files)
      classes = {}.compare_by_identity
      TracePoint.new(:call, :b_call) do |called|
        files[called.path] = true
        on = called.self
        on = CLASS_OF.bind_call(on) unless Module === on
        classes[on] ||= homes(on).each { |file| files[file] = true }
      rescue StandardError
        nil
      end
    end

    def homes(on)
      (@homes ||= {}.compare_by_identity)[on] ||= on.ancestors.filter_map { |one| (name = Module.instance_method(:name).bind_call(one)) && Object.const_source_location(name)&.first }.select { |file| ours?(file) }
    end

    def ours?(file)
      file.start_with?(ROOT) && !file.start_with?("#{ROOT}vendor/bundle/")
    end

    def write(dir, id, files)
      # Requests of one kind run the same files: what is listed for them is worked out once.
      set = (@sets ||= {})[files.sort!] ||= write_set(dir, files)
      File.open("#{dir}/ran.log", "a") do |log|
        log.flock(File::LOCK_EX)
        log.syswrite("#{id} #{set}\n")
      end
    end

    def write_set(dir, files)
      # Code that a library made from a file is named after it, with a remark in brackets.
      ran = files.map { |file| file.sub(/ \([^()]*\)\z/, "") }.uniq.select { |file| ours?(file) && File.file?(file) }
      # A constant is read without a call. The file that sets it is listed when a file that ran holds its name.
      ran |= ran.flat_map { |file| names_in(file) & constants.keys }.uniq.flat_map { |name| constants[name] }
      text = (ran | for_all).sort.join("\n") << "\n"
      set = Digest::MD5.hexdigest(text)
      unless File.exist?("#{dir}/#{set}.set")
        part = "#{dir}/#{set}.#{Process.pid}-#{Thread.current.object_id}.part"
        File.write(part, text)
        File.rename(part, "#{dir}/#{set}.set")
      end
      set
    end

    # What every request stands on: settings, routes, the words of each language, the versions of the libraries.
    def for_all
      @for_all ||= Dir["#{ROOT}config/**/*"].select { |file| File.file?(file) } + Dir["#{ROOT}Gemfile*"]
    end

    def names_in(file)
      (@names_in ||= {})[file] ||= File.read(file).scrub.scan(/\b[A-Z]\w*/).uniq
    end

    # The app's constants that are no class with methods to call, by name, with the files that set them.
    def constants
      @constants ||= ObjectSpace.each_object(Module).with_object({}) do |on, all|
        # Others only stand for one, and warn when they are asked.
        next if ![Module, Class].include?(CLASS_OF.bind_call(on)) || on.singleton_class?

        on.constants(false).each do |name|
          next if on.autoload?(name, false) || !ours?((file = on.const_source_location(name, false)&.first).to_s)

          value = on.const_get(name, false)
          (all[name.to_s] ||= []).push(file) if !(Module === value) || (Class === value && value <= Exception)
        end
      rescue StandardError
        next
      end
    end
  end
end

# Ruby itself counts the lines, each once. The folder holds the list of the changed files; what is written beside it is the usual form of a
# coverage report (LCOV). Only lines inside methods and blocks are told: the rest of a file runs when it is loaded, which says nothing of what
# people did, and neither does a block that ran before the first request.
module CrumbtrailLinesRan
  DIR = ENV["CRUMBTRAIL_LINES_RAN_DIR"].to_s
  LOCK = Mutex.new

  class << self
    def listen
      return if DIR.empty?

      @changed = File.readlines("#{DIR}/changed", chomp: true).to_h { |file| [File.basename(file), true] }
      require "coverage"
      require "ripper"
      return if @changed.empty? || Coverage.running?

      Coverage.start(oneshot_lines: true)
      at_exit { tell }
    rescue SystemCallError
      @changed = nil
    end

    def during
      return yield unless @changed

      tell(first: true) unless @begun
      begin
        yield
      ensure
        tell
      end
    end

    private

    def tell(first: false)
      LOCK.synchronize do
        return if first && @begun

        @begun = true
        Coverage.result(stop: false, clear: true).each do |file, ran|
          next unless @changed[File.basename(file)]

          (@files ||= {})[file] ||= listed(file)
          write(file, ran[:oneshot_lines] || [], first)
        end
      end
    rescue StandardError
      nil # these lines stay unknown to the check; the app goes on
    end

    # The lines inside methods, those inside other blocks, and the name and first line of each method.
    def listed(file)
      of = { methods: [], blocks: [], names: [], outside: [], spans: [], told: false }
      # Under another name: Ruby 3.4 would begin to count this file anew.
      walk(RubyVM::InstructionSequence.compile(File.read(file), "#{file} (its lines)"), :outside, of)
      # A line that is run as the file is loaded says nothing of the method or block that stands in it as well.
      of[:methods] = of[:methods].uniq - of[:outside]
      of[:blocks] = of[:blocks].uniq - of[:outside] - of[:methods]
      of[:parts] = parts(file, of)
      of
    end

    # A long text or list is one step for Ruby, which names its first line alone: the lines that go with one, by that one.
    def parts(file, of)
      plain, own = {}, {}
      Ripper.lex(File.read(file)).each do |(line, _), kind, text|
        own[line] = true if kind == :on_kw && %w[def end else elsif when in then rescue ensure class module].include?(text)
        next unless %i[on_ident on_const on_int on_float on_label on_tstring_content on_ivar on_symbol].include?(kind)

        text.each_line.with_index { |part, n| plain[line + n] = true if part.match?(/[[:alnum:]]/) }
      end
      can = of[:methods].sort
      of[:spans].flat_map { |from, to| (from..to).to_a }.uniq.each_with_object({}) do |line, all|
        next if !plain[line] || own[line] || of[:outside].include?(line) || of[:blocks].include?(line) || can.include?(line)

        before = can.reverse.find { |one| one < line }
        (all[before] ||= []) << line if before && of[:spans].any? { |from, to| before >= from && line <= to }
      end
    end

    def walk(code, inside, of)
      kind = code.to_a[9]
      if kind == :method
        inside = :methods
        of[:names] << [code.first_lineno, code.base_label]
        of[:spans] << [code.first_lineno, code.trace_points.map(&:first).max]
      elsif kind == :block && inside == :outside
        inside = :blocks
      end
      of[inside].concat(code.trace_points.filter_map { |line, event| line if event == :line })
      code.each_child { |child| walk(child, inside, of) }
    end

    def write(file, ran, first)
      of = @files[file]
      of[:blocks] -= ran if first
      can = of[:methods] + of[:blocks]
      said = ran & can
      return if said.empty? && of[:told]

      lines = ["SF:#{file}"]
      lines.concat(of[:names].map { |line, name| "FN:#{line},#{name}" }, (can + of[:parts].values.flatten).map { |line| "DA:#{line},0" }) unless of[:told]
      of[:told] = true
      lines.concat(said.flat_map { |line| [line, *of[:parts][line]] }.map { |line| "DA:#{line},1" })
      # A process that was forked writes a file of its own.
      (@out ||= {})[Process.pid] ||= "#{DIR}/lines-#{Process.pid}-#{rand(1 << 64).to_s(16)}.info"
      File.write(@out[Process.pid], lines.push("end_of_record", "").join("\n"), mode: "a")
    end
  end
end

CrumbtrailLinesRan.listen
