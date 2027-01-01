# frozen_string_literal: true

# Ruby because it runs inside the app's own runtime: a thin hook. All it does is write down which of the app's files a replayed
# request, or a job of it, ran; what that means is decided by the scan.
#
# Does nothing unless CRUMBTRAIL_FILES_RAN_DIR is set and the app runs on a private copy, which only a scan arranges: watching
# every call makes an app slower. Install: save as config/initializers/crumbtrail_files_ran.rb, beside crumbtrail_identity.rb.
# Needs Ruby 3.2. What a request does in a thread of its own making is not seen.
module CrumbtrailFilesRan
  ROOT = "#{Rails.root}/"
  CLASS_OF = Kernel.instance_method(:class)

  class << self
    def during(id)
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

    private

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
