# frozen_string_literal: true

namespace :tickets do
  desc 'Add a Backlog status option (is_backlog) to existing projects that lack one (idempotent)'
  task add_backlog_status: :environment do
    result = Projects::BacklogStatusBackfillService.call
    puts "Backlog-Status-Backfill: #{result.added} ergänzt, #{result.skipped} übersprungen (bereits vorhanden), " \
         "#{result.failed} fehlgeschlagen (siehe Log)."
  end

  desc 'Give the default status and priority options their names back where a save of the field ' \
       'form had replaced them with their keys. DRY_RUN=1 only counts.'
  task restore_option_names: :environment do
    result = Projects::OptionNameRestoreService.call(dry_run: ENV['DRY_RUN'] == '1')
    puts "tickets:restore_option_names#{' (DRY_RUN, nothing written)' if result.dry_run}: " \
         "#{result.options} options in #{result.fields} fields got their names back, #{result.failed} fields failed"
  end
end
