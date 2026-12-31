# frozen_string_literal: true

# The waiting half of bin/crumbtrail-jobs: works off what is queued each time it is asked.
# What waits for a later time stays: hundreds of mails may be waiting that no replayed request queued.
require 'socket'

module CrumbtrailJobs
  MOST = 1000

  def self.work_off
    ran = 0
    while ran < MOST
      claimed = SolidQueue::ReadyExecution.claim('*', 1, nil)
      break if claimed.empty?

      claimed.each do |execution|
        ran += 1
        begin
          Rails.application.executor.wrap { execution.perform }
        rescue StandardError => e
          # Solid Queue has saved it as failed, which is what the check compares.
          Rails.logger.error("#{e.class}: #{e.message}")
        end
      end
    end
    ran
  end
end

path = ENV.fetch('CRUMBTRAIL_JOBS_SOCKET')
FileUtils.rm_f(path)
server = UNIXServer.new(path)
loop do
  line = server.accept
  next unless line.gets

  begin
    line.puts "done #{CrumbtrailJobs.work_off}"
  rescue StandardError => e
    line.puts "failed #{e.class}: #{e.message}".tr("\n", ' ')
  ensure
    line.close
  end
rescue Errno::EPIPE, IOError
  next
end
