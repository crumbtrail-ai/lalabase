# frozen_string_literal: true

require 'rails_helper'
require Rails.root.join('db/migrate/20261227110000_let_the_ticket_head_follow_its_default')

# What:  the migration that takes the old default of a ticket's head (`assignees, tags`) out of the
#        stored view configurations, so those rows follow the default of today (issue #536).
# Why:   the first save of any setting had stored that pair, so nearly every row carries it without
#        anybody having chosen it. A row with any other list is somebody's choice and stays.
# How:   the real migration file on rows written past the model, as they stood before it.
RSpec.describe LetTheTicketHeadFollowItsDefault, type: :model do
  let(:migration) { described_class.new.tap { |instance| instance.verbose = false } }
  let(:organisation) { create(:organisation) }

  before { ActsAsTenant.current_tenant = organisation }

  # A row as it stood in the database, whatever the model would make of it.
  def row(columns, **attributes)
    create(:view_configuration, organisation: organisation, user: create(:user),
                                project: create(:project, organisation: organisation), **attributes)
      .tap { |config| config.update_columns(header_columns: columns) }
  end

  def columns_after_up(config)
    migration.up
    config.reload.header_columns
  end

  def column_default
    ViewConfiguration.connection.select_value(<<~SQL.squish)
      SELECT column_default FROM information_schema.columns
      WHERE table_schema = current_schema() AND table_name = 'view_configurations' AND column_name = 'header_columns'
    SQL
  end

  it 'lets a row with the old default follow the default' do
    expect(columns_after_up(row(%w[assignees tags]))).to be_nil
  end

  it 'does so for the rows of every organisation' do
    other = create(:organisation)
    foreign = ActsAsTenant.with_tenant(other) do
      create(:view_configuration, organisation: other, user: create(:user), project: create(:project, organisation: other))
        .tap { |config| config.update_columns(header_columns: %w[assignees tags]) }
    end

    migration.up

    expect(ActsAsTenant.without_tenant { foreign.reload.header_columns }).to be_nil
  end

  # The dialog recorded a way to show for every field, "off" for the ones that were not in the list.
  # It says nothing about a choice: the first change of any switch wrote all of them.
  it 'does so where the dialog had recorded the fields as "off", and leaves the record alone' do
    settings = { 'assignee_display' => 'initials', 'custom_field_display' => { 'custom_status' => 'off' } }
    config = row(%w[assignees tags], detail_settings: settings)

    expect(columns_after_up(config)).to be_nil
    expect(config.detail_settings).to eq(settings)
  end

  [
    %w[assignees], %w[tags], %w[tags assignees], %w[assignees tags created_at],
    %w[assignees custom_status tags], []
  ].each do |choice|
    it "leaves #{choice.inspect} as it is" do
      expect(columns_after_up(row(choice))).to eq(choice)
    end
  end

  it 'changes no date of a row' do
    config = row(%w[assignees tags])
    expect { migration.up }.not_to(change { config.reload.updated_at })
  end

  it 'takes the default of the column away, and brings both back on the way down' do
    follower = row(%w[assignees tags])
    chosen = row(%w[assignees created_at])
    migration.up
    expect(column_default).to be_nil

    migration.down

    expect(column_default).to eq("'[]'::jsonb")
    expect(follower.reload.header_columns).to eq(%w[assignees tags])
    expect(chosen.reload.header_columns).to eq(%w[assignees created_at])

    # The schema of the test database has the default taken away already, so only the way up
    # again shows that the migration does it.
    migration.up
    expect(column_default).to be_nil
  end
end
