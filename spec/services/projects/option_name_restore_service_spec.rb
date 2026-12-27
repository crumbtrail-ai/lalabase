# frozen_string_literal: true

require 'rails_helper'
require 'rake'

# What:  The options every project starts with get their names back where a save of the field form
#        had written the key over them (#526).
# Type:  Service spec, with the rake task that runs it.
# Why:   It runs over every project of an installation. So it may only touch what it knows: a
#        default option that is named by its key in every language.
RSpec.describe Projects::OptionNameRestoreService do
  # One row lock per field is how the service works, not an N+1.
  before { Prosopite.pause }
  after { Prosopite.resume }

  let(:organisation) { create(:organisation) }
  let(:project) { project_of(organisation) }
  let(:status) { field(project, 'status') }
  let(:priority) { field(project, 'priority') }

  def project_of(organisation)
    ActsAsTenant.with_tenant(organisation) do
      create(:project, organisation: organisation).tap { |project| Projects::DefaultAttributeService.new(project).call }
    end
  end

  def field(project, name)
    project.ticket_attribute_definitions.find_by!(name: name)
  end

  # What a save of the form did until 2026-12-27.
  def damage(definition, keys = definition.ordered_value_keys)
    write(definition, definition.allowed_values.map do |option|
      keys.include?(option['value']) ? option.merge('labels' => TicketAttributeDefinition.same_label(option['value'])) : option
    end)
  end

  def write(definition, options)
    definition.update_column(:options, definition.options.merge('allowed_values' => options))
  end

  it 'gives them their names in every language and changes nothing else' do
    before = [status, priority].map { |definition| definition.options.deep_dup }
    damage(status)
    damage(priority)

    result = described_class.call

    expect([status, priority].map { |definition| definition.reload.options }).to eq(before)
    expect(result).to have_attributes(options: 9, fields: 2, failed: 0)
  end

  it 'reaches the projects of every organisation' do
    others = field(project_of(create(:organisation)), 'status')
    before = others.options.deep_dup
    damage(status)
    damage(others, %w[new])

    expect(described_class.call).to have_attributes(options: 6, fields: 2)
    expect(others.reload.options).to eq(before)
  end

  it 'leaves a name somebody typed, also in one language only' do
    typed = status.allowed_values.map do |option|
      case option['value']
      when 'new' then option.merge('labels' => { 'de' => 'Eingang', 'en' => 'new' })
      when 'closed' then option.merge('labels' => { 'de' => 'closed', 'en' => 'Shut' })
      else option
      end
    end
    write(status, typed)

    expect(described_class.call).to have_attributes(options: 0, fields: 0)
    expect(status.reload.allowed_values).to eq(typed)
  end

  it 'leaves an option the project added, and the options of other fields' do
    own = status.allowed_values + [{ 'value' => 'waiting', 'labels' => { 'de' => 'waiting', 'en' => 'waiting' } },
                                   { 'value' => 'high', 'labels' => { 'de' => 'high', 'en' => 'high' } }]
    write(status, own)
    other = create(:ticket_attribute_definition, project: project, name: 'kind', field_type: 'select', options: {
                     'allowed_values' => [{ 'value' => 'new', 'labels' => { 'de' => 'new', 'en' => 'new' } }]
                   })

    expect { described_class.call }.not_to(change { [status, other].map { |definition| definition.reload.options } })
  end

  # A project turned its status into a field with several answers: no default field any more.
  it 'leaves a status field of another type' do
    damage(status)
    status.update_column(:field_type, 'multiselect')

    expect { described_class.call }.not_to(change { status.reload.options })
  end

  it 'keeps a name in a further language, and what else the field stores' do
    status.update_column(:options, status.options.merge('placeholders' => { 'de' => 'Bitte wählen' }))
    damage(status, %w[new])
    write(status, status.allowed_values.map do |option|
      option['value'] == 'new' ? option.deep_merge('labels' => { 'fr' => 'Nouveau' }) : option
    end)

    expect(described_class.call).to have_attributes(options: 1, fields: 1)
    expect(status.reload.allowed_values.first['labels']).to eq('de' => 'Neu', 'en' => 'New', 'fr' => 'Nouveau')
    expect(status.options['placeholders']).to eq('de' => 'Bitte wählen')
  end

  describe 'the row lock' do
    def locks(&)
      capture_sql(&).grep(/FROM "ticket_attribute_definitions".*FOR UPDATE/m).size
    end

    it 'is taken only for a field with something to restore, and by no dry run' do
      expect(locks { described_class.call }).to eq(0)

      damage(status)
      expect(locks { described_class.call(dry_run: true) }).to eq(0)
      expect(locks { described_class.call }).to eq(1)
    end

    it 'keeps what somebody saved between the first look and the lock' do
      damage(status, %w[new closed])
      typed = { 'de' => 'Eingang', 'en' => 'Inbox' }
      allow_any_instance_of(TicketAttributeDefinition).to receive(:with_lock).and_wrap_original do |lock, *args, &block|
        fresh = TicketAttributeDefinition.find(status.id)
        write(fresh, fresh.allowed_values.map { |option| option['value'] == 'new' ? option.merge('labels' => typed) : option })
        lock.call(*args, &block)
      end

      expect(described_class.call).to have_attributes(options: 1, fields: 1)
      expect(status.reload.allowed_values.pluck('labels').values_at(0, 3))
        .to eq([typed, { 'de' => 'Geschlossen', 'en' => 'Closed' }])
    end
  end

  it 'finds nothing the second time' do
    damage(status)
    described_class.call

    expect { described_class.call }.not_to(change { status.reload.updated_at })
    expect(described_class.call).to have_attributes(options: 0, fields: 0)
  end

  it 'logs a field that cannot be saved and goes on with the others' do
    damage(priority)
    damage(status)
    # Stored before the model refused it: Backlog and done on one option.
    write(status, status.allowed_values.map { |option| option.merge('system_functions' => %w[is_backlog is_closed]) })
    allow(Rails.logger).to receive(:warn)

    expect(described_class.call).to have_attributes(options: 4, fields: 1, failed: 1)
    expect(Rails.logger).to have_received(:warn).with(/#{status.id}/)
    expect(priority.reload.display_value('high', :de)).to eq('Hoch')
  end

  describe 'rake tickets:restore_option_names' do
    before(:all) do
      Rails.application.load_tasks unless Rake::Task.task_defined?('tickets:restore_option_names')
    end

    before do
      Rake::Task['tickets:restore_option_names'].reenable
      damage(status)
    end

    after { ENV.delete('DRY_RUN') }

    def run_task
      Rake::Task['tickets:restore_option_names'].invoke
    end

    it 'says what it restored' do
      expect { run_task }.to output("tickets:restore_option_names: 5 options in 1 fields got their names back, 0 fields failed\n").to_stdout
      expect(status.reload.display_value('new', :de)).to eq('Neu')
    end

    it 'counts the same and writes nothing with DRY_RUN=1' do
      ENV['DRY_RUN'] = '1'

      expect { run_task }.to output(/\(DRY_RUN, nothing written\): 5 options in 1 fields/).to_stdout
      expect(status.reload.display_value('new', :de)).to eq('new')
    end

    # It cannot tell a replaced name from one somebody chose to be like the key.
    it 'is not one of the tasks every deploy runs' do
      expect(Lalabase::DataBackfills::TASKS).not_to include('tickets:restore_option_names')
    end
  end
end
