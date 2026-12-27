# frozen_string_literal: true

# Applies (or restores) the changes of a bulk run to ONE ticket inside its
# own savepoint and answers with the ticket's line of the run record
# (doc/ticket_bulk_edit_plan.md, slice 6). A ticket that cannot take the
# change rolls back its savepoint and is named with a code; the actor, which is
# the loop around this, commits the others. The rescue lives here and not in
# the actor on purpose: the actor's contract keeps the failure mapping in
# BaseActor#with_error_mapping, and this is not a failure of the run but the
# result of one ticket.
#
# Entry point: call
module Tickets
  class ChangeApplier
    def self.call(ticket:, changes:, current_user:, activity_context:, restore_from: nil)
      new(ticket: ticket, changes: changes, current_user: current_user,
          activity_context: activity_context, restore_from: restore_from).call
    end

    # restore_from: the previous values of this ticket from the original run;
    # given, the changes are restored instead of applied.
    def initialize(ticket:, changes:, current_user:, activity_context:, restore_from: nil)
      @ticket = ticket
      @changes = changes
      @current_user = current_user
      @activity_context = activity_context
      @restore_from = restore_from
    end

    def call
      @ticket.updater = @current_user
      @ticket.activity_context = @activity_context
      before = nil
      Ticket.transaction(requires_new: true) do
        before = @restore_from ? restore : apply
      end
      { 'ok' => true, 'number' => @ticket.number, 'before' => before }
    rescue ActiveRecord::RecordInvalid
      { 'ok' => false, 'number' => @ticket.number, 'error' => 'invalid' }
    rescue Tickets::Changes::NotApplicable => e
      { 'ok' => false, 'number' => @ticket.number, 'error' => e.code.to_s }
    end

    private

    # Whether a value may go can hang on another field of the same run (required
    # while the status is "wip"). So it is asked once every change is written,
    # of the ticket the run leaves behind: the order of the changes decides
    # nothing, and a refusal rolls all of them back.
    def apply
      before = @changes.to_h { |change| [change.key, change.apply(@ticket)] }
      @changes.each { |change| change.refuse_loss!(@ticket, before[change.key]) }
      before
    end

    def restore
      @changes.to_h do |change|
        change.restore(@ticket, @restore_from[change.key])
        [change.key, @restore_from[change.key]]
      end
    end
  end
end
