# frozen_string_literal: true

require 'rails_helper'

# What: Which billings the time list and the booking forms offer, and which of
#       them a write takes.
# Type: Request spec over the rendered pages and the writes behind them.
# Why:  A billing is changed by an account admin, by somebody with the finance
#       role, and by whoever created it (TimeSessionGroupPolicy#update?). The
#       panel "Abrechnen in" and both booking forms offered every open billing
#       of the organisation to everybody who books time, and the panel made a
#       new one for all of them. A page offers what its reader may change, and a
#       write takes nothing else.
RSpec.describe 'Time list: whose billings it offers', :ci_guard, type: :request do
  let(:organisation) { create(:organisation) }
  let(:project) { with_tenant { create(:project, organisation: organisation, name: 'Hafenbau') } }

  let(:admin) { person(:admin_role) }
  let(:finance) { booker(:role, title: 'Finance') }
  let(:member) { booker(:role) }

  # Kept by the admin, with the admin's time in it: nobody else's business.
  let!(:office_billing) { billing('Rechnung Kaimauer', by: admin).tap { |group| book(by: admin, group: group) } }

  before { ActsAsTenant.current_tenant = organisation }
  after { ActsAsTenant.current_tenant = nil }

  def with_tenant(&)
    ActsAsTenant.with_tenant(organisation, &)
  end

  def person(role, **attributes)
    with_tenant do
      create(:user).tap do |user|
        create(:membership, user: user, organisation: organisation, active: true,
                            role: create(role, organisation: organisation, **attributes))
      end
    end
  end

  # Somebody who books time in the project and sees and edits their own.
  def booker(role, **attributes)
    person(role, **attributes).tap do |user|
      with_tenant do
        create(:time_session_permission, user: user, project: project,
                                         can_view_own: true, can_create_own: true, can_edit_own: true)
      end
    end
  end

  def billing(name, by:, **attributes)
    with_tenant { create(:time_session_group, organisation: organisation, name: name, creator: by, **attributes) }
  end

  def book(by:, group: nil)
    with_tenant do
      create(:time_session, organisation: organisation, project: project, creator: by, duration: 30,
                            description: 'Vor Ort', time_session_group: group)
    end
  end

  # A billing the member created, with their own time in it.
  def billing_of_the_member
    billing('Reisezeiten Mai', by: member).tap { |group| book(by: member, group: group) }
  end

  def billing_of(booking)
    with_tenant { TimeSession.find(booking.id).time_session_group_id }
  end

  def doc
    Nokogiri::HTML(response.body)
  end

  def get_list
    get organisation_time_sessions_path(organisation, date_range: 'all')
    expect(response).to have_http_status(:ok)
  end

  def panel
    doc.at_css('#bulk-action-bar')
  end

  # The options of the panel, "new" for the row that makes a billing.
  def panel_offers
    panel.css('input[name="existing_group_id"]').pluck('value')
  end

  # The bookings with a checkbox, on the desk and on the phone alike.
  def selectable_bookings
    boxes = doc.css('input[data-time-session-bulk-target="checkbox"]').pluck('value')
    expect(boxes.tally.values.uniq).to eq([2]) if boxes.any?
    boxes.uniq
  end

  # The billing field of the form on the page: its options, or nil without one.
  def form_offers
    doc.at_css('select[name="time_session[time_session_group_id]"]')&.css('option')&.pluck('value')
  end

  def link_to_a_new_billing
    doc.at_css(%(a[href="#{new_organisation_time_session_group_path(organisation)}"]))
  end

  describe 'the list' do
    # Every open one of this organisation: an invoiced billing takes no more
    # time, and a billing of another organisation is nobody's business here.
    it 'offers an account admin every open billing, a new one and every booking' do
      own = book(by: admin)
      foreign = book(by: member)
      billing('Schon berechnet', by: admin, billed: true, invoice_number: 'R-7')
      ActsAsTenant.with_tenant(create(:organisation)) { create(:time_session_group, organisation: ActsAsTenant.current_tenant) }
      sign_in admin

      get_list

      expect(panel_offers).to contain_exactly(office_billing.id, 'new')
      expect(form_offers).to contain_exactly('', office_billing.id)
      expect(link_to_a_new_billing).to be_present
      expect(selectable_bookings).to include(own.id, foreign.id)
    end

    it 'offers somebody with the finance role every open billing, a new one and their own bookings' do
      own = book(by: finance)
      sign_in finance

      get_list

      expect(panel_offers).to contain_exactly(office_billing.id, 'new')
      expect(form_offers).to contain_exactly('', office_billing.id)
      expect(link_to_a_new_billing).to be_present
      expect(selectable_bookings).to contain_exactly(own.id)
    end

    it 'offers whoever created a billing that one alone, and no new one' do
      own_billing = billing_of_the_member
      loose = book(by: member)
      sign_in member

      get_list

      expect(panel_offers).to contain_exactly(own_billing.id)
      expect(form_offers).to contain_exactly('', own_billing.id)
      expect(link_to_a_new_billing).to be_nil
      expect(selectable_bookings).to include(loose.id)
      expect(response.body).not_to include('Rechnung Kaimauer')
    end

    it 'offers a billing of their own that holds nothing of theirs, and takes time into it' do
      own_billing = billing('Reisezeiten Mai', by: member)
      loose = book(by: member)
      sign_in member

      get_list
      expect(panel_offers).to contain_exactly(own_billing.id)
      expect(selectable_bookings).to contain_exactly(loose.id)

      post bulk_assign_group_organisation_time_sessions_path(organisation),
           params: { time_session_ids: [loose.id], existing_group_id: own_billing.id }
      expect(billing_of(loose)).to eq(own_billing.id)
    end

    it 'offers everybody else nothing: no name, no panel, no checkbox, no field' do
      book(by: member)
      sign_in member

      get_list

      expect(response.body).to include('Vor Ort')
      expect(response.body).not_to include('Rechnung Kaimauer')
      expect(panel).to be_nil
      expect(doc.at_css('[data-controller~="time-session-bulk"]')).to be_nil
      expect(doc.css('[data-time-session-bulk-target]')).to be_empty
      expect(form_offers).to be_nil
      expect(link_to_a_new_billing).to be_nil
    end

    # Taking time out of a billing changes that billing. The booking of the
    # member sits in one the admin keeps, so it stays there.
    it 'has no checkbox at a booking in a billing the reader may not change' do
      billing_of_the_member
      loose = book(by: member)
      kept = book(by: member, group: office_billing)
      sign_in member

      get_list

      expect(selectable_bookings).to include(loose.id)
      expect(selectable_bookings).not_to include(kept.id)
    end
  end

  describe 'the form on a ticket' do
    def get_form(booking = nil)
      get booking ? edit_organisation_project_time_session_path(organisation, project, booking) : new_organisation_project_time_session_path(organisation, project)
      expect(response).to have_http_status(:ok)
    end

    it 'offers somebody with the finance role every open billing' do
      booking = book(by: finance)
      sign_in finance

      [nil, booking].each do |record|
        get_form(record)

        expect(form_offers).to contain_exactly('', office_billing.id)
        expect(link_to_a_new_billing).to be_present
      end
    end

    it 'offers whoever created a billing that one alone' do
      own_billing = billing_of_the_member
      booking = book(by: member)
      sign_in member

      [nil, booking].each do |record|
        get_form(record)

        expect(form_offers).to contain_exactly('', own_billing.id)
        expect(link_to_a_new_billing).to be_nil
      end
    end

    it 'has no billing field for everybody else' do
      booking = book(by: member)
      sign_in member

      [nil, booking].each do |record|
        get_form(record)

        expect(form_offers).to be_nil
        expect(response.body).not_to include('Rechnung Kaimauer')
      end
    end

    # A list that leaves out the billing the booking is in would come back with
    # the blank one chosen, and saving a corrected description would take the
    # booking out of its billing without anybody asking for it.
    it 'has no billing field for a booking in a billing the reader may not change' do
      billing_of_the_member
      kept = book(by: member, group: office_billing)
      sign_in member

      get_form(kept)

      expect(form_offers).to be_nil
    end
  end

  describe 'the assignment of the panel' do
    def assign(booking, **target)
      post bulk_assign_group_organisation_time_sessions_path(organisation),
           params: { time_session_ids: [booking.id], **target }
    end

    def billings
      with_tenant { TimeSessionGroup.pluck(:name) }
    end

    it 'makes a new billing for somebody with the finance role' do
      booking = book(by: finance)
      sign_in finance

      assign(booking, create_new_group: 'true', new_group_name: 'Rechnung Steg')

      expect(billings).to include('Rechnung Steg')
      expect(billing_of(booking)).to eq(with_tenant { TimeSessionGroup.find_by!(name: 'Rechnung Steg').id })
    end

    it 'makes none for a member, not even for one who created a billing before' do
      billing_of_the_member
      booking = book(by: member)
      sign_in member

      assign(booking, create_new_group: 'true', new_group_name: 'Rechnung Steg')

      expect(flash[:alert]).to eq(I18n.t('shared.errors.not_authorized'))
      expect(billings).not_to include('Rechnung Steg')
      expect(billing_of(booking)).to be_nil
    end

    it 'takes no booking out of a billing the person may not change' do
      own_billing = billing_of_the_member
      kept = book(by: member, group: office_billing)
      sign_in member

      assign(kept, existing_group_id: own_billing.id)

      expect(flash[:alert]).to eq(I18n.t('shared.errors.not_authorized'))
      expect(billing_of(kept)).to eq(office_billing.id)
    end

    it 'moves a booking from one billing to another for somebody with the finance role' do
      target = billing('Rechnung Steg', by: admin)
      booking = book(by: finance, group: office_billing)
      sign_in finance

      assign(booking, existing_group_id: target.id)

      expect(billing_of(booking)).to eq(target.id)
    end
  end

  describe 'the billing of a new booking' do
    def book_through_the_form(**attributes)
      post organisation_project_time_sessions_path(organisation, project),
           params: { time_session: { duration_string: '0:30', occurred_on: Date.current.to_s, **attributes } }
    end

    def last_booking
      with_tenant { TimeSession.where(creator: member).order(:created_at).last }
    end

    it 'is one the person may change' do
      own_billing = billing_of_the_member
      sign_in member

      book_through_the_form(description: 'Anfahrt', time_session_group_id: own_billing.id)

      expect(last_booking).to have_attributes(description: 'Anfahrt', time_session_group_id: own_billing.id)
    end

    it 'is no other: nothing is booked' do
      billing_of_the_member
      sign_in member

      expect { book_through_the_form(time_session_group_id: office_billing.id) }
        .not_to(change { with_tenant { TimeSession.count } })
    end

    # Seeing everybody's hours in the project shows the billing and gives no
    # right to change it.
    it 'is not one the person only sees' do
      with_tenant { member.time_session_permissions.find_by!(project: project).update!(can_view_all: true) }
      sign_in member

      expect { book_through_the_form(time_session_group_id: office_billing.id) }
        .not_to(change { with_tenant { TimeSession.count } })
      expect(flash[:alert]).to eq(I18n.t('shared.errors.not_authorized'))
    end

    it 'may stay empty for everybody who books' do
      sign_in member

      book_through_the_form(description: 'Anfahrt', time_session_group_id: '')

      expect(last_booking).to have_attributes(description: 'Anfahrt', time_session_group_id: nil)
    end
  end

  describe 'the billing of a booking that is edited' do
    def edit(booking, **attributes)
      patch organisation_project_time_session_path(organisation, project, booking), params: { time_session: attributes }
    end

    def description_of(booking)
      with_tenant { TimeSession.find(booking.id).description }
    end

    it 'changes to one the person may change, and back to none' do
      own_billing = billing_of_the_member
      booking = book(by: member)
      sign_in member

      edit(booking, time_session_group_id: own_billing.id)
      expect(billing_of(booking)).to eq(own_billing.id)

      edit(booking, time_session_group_id: '')
      expect(billing_of(booking)).to be_nil
    end

    it 'changes to no other, and the rest of the edit is not saved either' do
      booking = book(by: member)
      sign_in member

      edit(booking, description: 'Geändert', time_session_group_id: office_billing.id)

      expect(billing_of(booking)).to be_nil
      expect(description_of(booking)).to eq('Vor Ort')
    end

    describe 'in a billing the person may not change' do
      let!(:own_billing) { billing_of_the_member }
      let!(:kept) { book(by: member, group: office_billing) }

      { 'no billing' => '', 'a billing of their own' => :own_billing }.each do |choice, value|
        it "stays there when the form names #{choice}" do
          sign_in member

          edit(kept, description: 'Geändert', time_session_group_id: value.is_a?(Symbol) ? own_billing.id : value)

          expect(flash[:alert]).to eq(I18n.t('shared.errors.not_authorized'))
          expect(billing_of(kept)).to eq(office_billing.id)
          expect(description_of(kept)).to eq('Vor Ort')
        end
      end
    end

    # A page opened before this rule still sends the billing the booking is in.
    # That is no change, so nobody is asked for a right.
    it 'may be named unchanged, or not at all, by whoever edits the booking' do
      kept = book(by: member, group: office_billing)
      sign_in member

      edit(kept, description: 'Mit Feld', time_session_group_id: office_billing.id)
      expect(description_of(kept)).to eq('Mit Feld')
      expect(billing_of(kept)).to eq(office_billing.id)

      edit(kept, description: 'Ohne Feld')
      expect(description_of(kept)).to eq('Ohne Feld')
      expect(billing_of(kept)).to eq(office_billing.id)
    end

    # The billing holds nothing the person sees once their last booking is out.
    # It is still theirs, so the step can be taken back.
    it 'goes back into a billing of their own that is empty now' do
      own_billing = billing('Reisezeiten Mai', by: member)
      booking = book(by: member, group: own_billing)
      sign_in member

      edit(booking, time_session_group_id: '')
      expect(billing_of(booking)).to be_nil

      get edit_organisation_project_time_session_path(organisation, project, booking)
      expect(form_offers).to contain_exactly('', own_billing.id)

      edit(booking, time_session_group_id: own_billing.id)
      expect(billing_of(booking)).to eq(own_billing.id)
    end

    it 'leaves a billing for somebody with the finance role' do
      booking = book(by: finance, group: office_billing)
      sign_in finance

      edit(booking, time_session_group_id: '')

      expect(billing_of(booking)).to be_nil
    end
  end
end
