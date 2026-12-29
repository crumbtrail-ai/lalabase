# frozen_string_literal: true

require 'rails_helper'

# What:  the lane of "Inhalte finden" and the door behind its form: who may look, set up,
#        change and take away the second access, and what a refusal draws.
# Why:   whoever stores an access here sends the texts of the whole organisation to it.
# How:   real requests with the SDK cut at the wire (ChatWire). The rules of the check and
#        of the write have their own specs.
RSpec.describe 'The own access for finding content', :chat_wire, :ci_guard, type: :request do
  include AiAccessSenders
  include ManagementLaneHelpers

  let(:organisation) do
    create(:organisation, ai_enabled: true, ai_provider: 'anthropic', ai_access_token: wire.key('chat'), preferred_chat_model: 'claude-test')
  end
  let(:admin) { ai_access_person(:admin, organisation) }
  let(:path) { organisation_ai_search_access_path(organisation) }
  let(:typed) { { embedding_provider: 'openai', embedding_access_token: wire.key('typed') } }
  let(:compatible) do
    { embedding_provider: 'openai_compatible', embedding_access_token: wire.key('typed'),
      embedding_api_base: 'http://ki.example.com/v1', embedding_model: 'bge-m3' }
  end

  around { |example| with_test_queue_adapter { example.run } }

  def text(key, **) = I18n.t(key, locale: admin.language_preference, **)

  def page = Nokogiri::HTML(response.body)

  def lane = management_lane(path)

  def set_up
    organisation.update!(embedding_provider: 'openai', embedding_access_token: wire.key('stored'))
  end

  describe 'for an admin' do
    before { sign_in admin }

    # The page asks the provider of the key for the names of its models. The lane opens at a
    # click and has no use for them.
    it 'opens beside the table with what it is good for and the form, and asks no provider' do
      drawn = lane

      expect(response).to have_http_status(:ok)
      expect(wire.calls).to be_empty
      expect(drawn['data-row-link']).to eq('ai_finding_link')
      expect(drawn.at_css('.management-lane__head').text.squish).to include(text('ai_access.finding.title'), text('ai_access.finding.missing_title'))
      expect(drawn.at_css('[data-finding]')['data-finding']).to eq('missing')
      expect(drawn.css('.ai-access__examples li').size).to eq(4)
      form = drawn.at_css('#ai_finding_form')
      expect(form.at_css('[name=lane]')).to be_present
      # The page kept for "back" goes without the lane, and so without a typed key.
      expect(drawn.key?('data-turbo-temporary')).to be(true)
      expect(form.at_css("a[href='#{organisation_ai_settings_path(organisation)}'][data-action='management-lane#close']").text).to eq(text('ai_access.cancel'))

      get organisation_ai_settings_path(organisation)
      expect(page.at_css("a#ai_finding_link[href='#{path}'][data-turbo-frame=management_lane]")).to be_present
      expect(page.at_css('.management-split')['data-management-lane-enter-class']).to eq('management-lane--enter')
      # Every row of the table is three cells wide, also a head with a link at its end.
      widths = page.css('#ai_areas tr').map { |row| row.element_children.sum { |cell| (cell['colspan'] || 1).to_i } }
      expect(widths.uniq).to eq([3])
      expect(wire.calls.map(&:first)).to eq(['GET'])
    end

    # Closed, the lane tells nobody that new texts are not read.
    it 'says at the access in force that nothing is read, with the way into the lane' do
      set_up
      ActsAsTenant.with_tenant(organisation) do
        create(:note, organisation:, project: create(:project, organisation:), create_embeddings: true, embeddings_creation_flag: nil)
      end
      row = "[data-current-access] .ai-access__rows > div:has(a[href='#{path}'])"
      get organisation_ai_settings_path(organisation)
      expect(page.at_css(row)).to be_nil

      allow(EmbeddingReprocessingService).to receive(:pause_reason).and_return(:quota)
      get organisation_ai_settings_path(organisation)
      expect(page.at_css("#{row} dd").text.squish).to eq(text('ai_access.finding.states.paused'))
      expect(page.at_css("#{row} a")['data-turbo-frame']).to eq('management_lane')
    end

    it 'is a page of its own for whoever opens the address, with nothing of the lane' do
      get path

      expect(response).to have_http_status(:ok)
      expect(page.at_css('main #ai_finding_form')).to be_present
      expect(page.css('.management-lane, [name=lane], [data-action*=management-lane]')).to be_empty
    end

    # A link somebody sends must not put an address of its own where a key is typed.
    it 'takes nothing into the form from the address it is opened with' do
      get path, params: compatible

      form = page.at_css('main #ai_finding_form')
      expect(form.at_css('[name=embedding_provider] option[selected]')['value']).to eq('openai')
      expect(form.css('[name=embedding_api_base], [name=embedding_model], [name=embedding_access_token]').pluck('value').compact_blank).to be_empty
    end

    # Nothing is prepared yet, and the page of its own has no table that says why.
    it 'says while the AI is switched off that a stored access waits, with a way to its index only later' do
      set_up
      index = "a[href='#{organisation_ai_sync_status_path(organisation)}']"
      expect(lane.at_css(index)).to be_present

      organisation.update!(ai_enabled: false)
      drawn = lane
      expect(drawn.at_css('[data-finding=waiting]').text).to include(text('ai_access.finding.states.waiting'))
      expect(drawn.at_css(index)).to be_nil

      off = text('views.organisations.ai_settings.show.status_line_inactive_html', link: text('views.organisations.ai_settings.show.status_line_overview_link'))
      get path
      expect(page.at_css('main').text.squish).to include(off)
      organisation.update!(ai_enabled: true)
      get path
      expect(page.at_css('main').text.squish).not_to include(off)
    end

    # The examples sell what is not there yet. In front of a working access they are in the way.
    it 'keeps the examples away from an access of its own that works' do
      set_up
      expect(lane.at_css('[data-finding=ready]').css('.ai-access__examples')).to be_empty
    end

    it 'leads to the access while none is set up, where no table stands beside it' do
      organisation.update_columns(ai_provider: nil, ai_access_token: nil, preferred_chat_model: nil)
      get path
      expect(response).to redirect_to(organisation_ai_settings_path(organisation))
    end

    it 'asks the provider, stores the access and starts reading the texts' do
      expect { patch path, params: typed }.to have_enqueued_job(Embeddings::BackfillOrganisationJob).with(organisation)

      expect(response).to redirect_to(organisation_ai_settings_path(organisation))
      expect(flash[:notice]).to eq(text('flash.ai_search_access.saved'))
      expect(organisation.reload).to have_attributes(embedding_provider: 'openai', embedding_access_token: wire.key('typed'))
      expect(wire.calls.map(&:last)).to eq(['typed'])
    end

    it 'says that nothing is read yet while the AI is switched off' do
      organisation.update!(ai_enabled: false)
      expect { patch path, params: typed }.not_to have_enqueued_job
      expect(flash[:notice]).to eq(text('flash.ai_search_access.saved_while_off'))
    end

    it 'leads to the page of the review where the operator has taken charge of the index' do
      allow(Embeddings::Installation).to receive(:tracked?).and_return(true)
      patch path, params: typed
      expect(response).to redirect_to(confirm_package_organisation_ai_settings_path(organisation, ai_package_id: ''))
      expect(flash[:notice]).to eq(text('flash.ai_search_access.saved_for_review'))

      # Also while the AI is off: the model waits for the approval, not for the switch alone.
      organisation.update!(ai_enabled: false)
      patch path, params: typed
      expect(flash[:notice]).to eq(text('flash.ai_search_access.saved_for_review'))
    end

    it 'draws the form again for a refusal, with everything that was typed but the key' do
      patch path, params: compatible

      expect(response).to have_http_status(:unprocessable_content)
      form = page.at_css('main #ai_finding_form')
      expect(form.at_css('#ai_finding_problem').text.strip).to eq(text('services.actors.save_ai_search_access.api_base_not_https'))
      expect(form.at_css('[name=embedding_provider] option[selected]')['value']).to eq('openai_compatible')
      expect(form.at_css('[name=embedding_api_base]')['value']).to eq('http://ki.example.com/v1')
      expect(form.at_css('[name=embedding_model]')['value']).to eq('bge-m3')
      expect(form.at_css('[name=embedding_access_token]')['value']).to be_nil
      expect(response.body).not_to include(wire.key('typed'))
      expect(organisation.reload).not_to be_ai_own_search_stored
      expect(wire.calls.count { |call| call.last == 'typed' }).to eq(0)
    end

    # A form in the lane leaves its frame, so that a save draws the whole page again. Its
    # refusal has to draw the lane alone, or the page and what was chosen in it are gone.
    it 'draws only the lane again for a form that stood in it' do
      patch path, params: compatible.merge(lane: 1)

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.media_type).to eq(Mime[:turbo_stream].to_s)
      expect(page.css('main, turbo-frame#management_lane')).to be_empty
      drawn = page.at_css('turbo-stream[action=update][target=management_lane] .management-lane')
      expect(drawn['data-row-link']).to eq('ai_finding_link')
      problem = drawn.at_css('#ai_finding_problem')
      expect(problem.text.strip).to eq(text('services.actors.save_ai_search_access.api_base_not_https'))
      # It takes the focus: the lane does not take it where something in it does.
      expect(problem.key?('autofocus')).to be(true)
      form = drawn.at_css('#ai_finding_form')
      expect(form.at_css('[name=embedding_api_base]')['value']).to eq('http://ki.example.com/v1')
      # Sent again, it still says where it stands.
      expect(form.at_css('[name=lane]')['value']).to be_present
      expect(response.body).not_to include(wire.key('typed'))
    end

    it 'escapes what a provider answered' do
      wire.status = '400 Bad Request'
      wire.on_request = ->(_) { { error: { message: '<img src=x onerror=1>', type: 'invalid_request_error' } } }
      patch path, params: typed
      expect(page.at_css('#ai_finding_problem').text).to include('<img src=x onerror=1>')
      expect(page.css('#ai_finding_problem img')).to be_empty
    end

    # The access went away in another tab. The comparison that stands there now has no form.
    it 'says a refusal on the page where there is no form any more, and else only at the form' do
      problem = text('services.actors.save_ai_search_access.api_base_not_https')
      patch path, params: compatible
      expect(flash[:alert]).to be_nil

      organisation.update_columns(ai_provider: nil, ai_access_token: nil, preferred_chat_model: nil)
      patch path, params: compatible.merge(lane: 1)
      expect(response).to redirect_to(organisation_ai_settings_path(organisation))
      expect(response).to have_http_status(:see_other)
      expect(flash[:alert]).to eq(problem)
    end

    # The access moved between the question to the provider and the write.
    it 'draws the access as it is stored when the write is refused' do
      set_up
      wire.on_request = lambda do |call|
        next unless call.last == 'typed'

        Organisation.find(organisation.id).update!(embedding_provider: 'openai_compatible', embedding_api_base: 'https://other.example.com/v1',
                                                   embedding_model: 'other-model', embedding_dims: 1024)
        nil
      end
      patch path, params: typed.merge(lane: 1)

      expect(response).to have_http_status(:unprocessable_content)
      expect(page.at_css('#ai_finding_problem').text.strip).to eq(text('services.actors.stale_object'))
      expect(page.at_css('.management-lane__head').text).to include('other.example.com')
    end

    # The actor assigns before it finds the name taken, here by an index that came meanwhile.
    # What it assigned is not stored, so the page must not offer it for removal.
    it 'draws nothing of what the write refused as if it were stored' do
      wire.on_request = lambda do |call|
        next unless call.last == 'typed'

        ActsAsTenant.with_tenant(organisation) { create(:embedding_space, organisation:, ai_credential_id: create(:ai_credential).id) }
        nil
      end
      patch path, params: typed

      expect(response).to have_http_status(:unprocessable_content)
      expect(page.at_css('#ai_finding_problem').text.strip).to eq(text('services.actors.save_ai_search_access.conflict'))
      expect(page.at_css("a[href='#{path}'][data-turbo-method=delete]")).to be_nil
      expect(organisation.reload).not_to be_ai_own_search_stored
    end

    it 'takes a new key where the stored one cannot be read any more' do
      set_up
      Organisation.where(id: organisation.id).update_all("embedding_access_token = 'no ciphertext'")
      patch path, params: typed
      expect(response).to redirect_to(organisation_ai_settings_path(organisation))
      expect(organisation.reload.embedding_access_token).to eq(wire.key('typed'))
    end

    it 'says beside a package what the AI can do with it and who decides, without a form' do
      organisation.update!(ai_package: create(:ai_package, :with_tiers, active: true), ai_package_tier_key: 'fast')
      drawn = lane

      expect(drawn.at_css('.management-lane__head').text.squish).to include(text('ai_access.finding.in_package', provider: 'OpenAI (GPT)'))
      expect(drawn.css('.ai-access__examples li').size).to eq(4)
      expect(drawn.text.squish).to include(text('ai_access.finding.package_hint'))
      expect(drawn.at_css("a[href='#{organisation_ai_sync_status_path(organisation)}']")).to be_present
      expect(drawn.css('form')).to be_empty

      # The key that rests behind the package is not used to ask for a list nobody picks from.
      get organisation_ai_settings_path(organisation)
      expect(wire.calls).to be_empty
    end

    it 'says where the access of a package cannot be used, with nothing to promise or to set up' do
      package = create(:ai_package, :with_tiers, active: true)
      package.embedding_credential.update_columns(enabled: false)
      organisation.update!(ai_package: package, ai_package_tier_key: 'fast')
      drawn = lane

      expect(drawn.at_css('.management-lane__head').text.squish).to include(text('ai_access.finding.broken_title'))
      expect(drawn.at_css('[data-finding=broken]').text.squish).to include(text('ai_access.finding.states.broken'), text('ai_access.finding.package_hint'))
      expect(drawn.css('form, .ai-access__examples, .ai-access__action')).to be_empty
    end

    it 'refuses beside a package' do
      organisation.update!(ai_package: create(:ai_package, :with_tiers, active: true))
      patch path, params: typed
      expect(response).to redirect_to(organisation_ai_settings_path(organisation))
      expect(flash[:alert]).to eq(text('services.actors.save_ai_search_access.package_governs'))
      expect(organisation.reload).not_to be_ai_own_search_stored
    end

    it 'takes the access away again' do
      set_up
      delete path
      expect(response).to redirect_to(organisation_ai_settings_path(organisation))
      expect(response).to have_http_status(:see_other)
      expect(flash[:notice]).to eq(text('flash.ai_search_access.removed'))
      expect(organisation.reload).not_to be_ai_own_search_stored
      expect(organisation.ai_access_token).to eq(wire.key('chat'))
    end

    # A package rests the own access and leaves its key stored. Taking the key away must not
    # cost the package first.
    it 'takes a resting access away beside a package and leaves the package as it is' do
      set_up
      package = create(:ai_package, :with_tiers, active: true)
      index = ActsAsTenant.with_tenant(organisation) { create(:embedding_space, organisation:, ai_credential_id: package.embedding_credential_id) }
      organisation.update!(ai_package: package, ai_package_tier_key: 'fast', active_embedding_space_id: index.id)

      drawn = lane
      expect(drawn.at_css('form')).to be_nil
      expect(drawn.text).to include(text('ai_access.finding.resting'))
      expect(drawn.at_css("a[href='#{path}'][data-turbo-method=delete]")['data-turbo-confirm']).to eq(text('ai_access.finding.resting_confirm'))

      delete path
      expect(organisation.reload).to have_attributes(ai_own_search_stored?: false, ai_package_id: package.id, ai_package_tier_key: 'fast',
                                                     active_embedding_space_id: index.id)
      drawn = lane
      expect(drawn.text).to include(text('ai_access.finding.package_hint'))
      expect(drawn.at_css("a[href='#{path}']")).to be_nil
    end

    # Its own index answers: during a switch until the index of the package is complete, after
    # the operator went back to it, and while the access of the package cannot be used.
    describe 'beside a package, while the own index still answers' do
      let(:package) { create(:ai_package, :with_tiers, active: true) }

      def index_of_the_access = ActsAsTenant.with_tenant(organisation) { Embeddings::EnsureSpace.call(organisation:) }.id

      def select_package
        choice = Actors::SelectAiPackage.selection_params(organisation, package:, tier_key: 'fast')
        expect(Actors::SelectAiPackage.call(organisation:, current_user: admin, params: { ai_package_id: package.id, **choice })).to be_success
        organisation.reload
      end

      before do
        set_up
        organisation.update!(active_embedding_space_id: index_of_the_access)
      end

      it 'says so and offers the removal once the package answers' do
        select_package
        expect(Lalabase::Llm::Factory).to be_embedding_switch_pending(organisation)
        drawn = lane
        expect(drawn.text).to include(text('ai_access.finding.still_needed'))
        expect(drawn.text).not_to include(text('ai_access.finding.resting'))
        expect(drawn.at_css("a[href='#{path}']")).to be_nil

        organisation.update!(active_embedding_space_id: index_of_the_access)
        drawn = lane
        expect(drawn.text).to include(text('ai_access.finding.resting'))
        expect(drawn.text).not_to include(text('ai_access.finding.still_needed'))
        expect(drawn.at_css("a[href='#{path}']")).to be_present
      end

      it 'offers no removal either where no switch is pending' do
        organisation.update!(ai_package: package, ai_package_tier_key: 'fast')
        expect(Lalabase::Llm::Factory).not_to be_embedding_switch_pending(organisation)
        drawn = lane
        expect(drawn.text).to include(text('ai_access.finding.still_needed'))
        expect(drawn.at_css("a[href='#{path}']")).to be_nil
      end

      it 'offers no removal while the access of the package cannot be used' do
        select_package
        package.embedding_credential.update_columns(enabled: false)
        expect(Lalabase::Llm::Factory).not_to be_embedding_switch_pending(Organisation.find(organisation.id))
        drawn = lane
        expect(drawn.text).to include(text('ai_access.finding.still_needed'))
        expect(drawn.at_css("a[href='#{path}']")).to be_nil
      end
    end

    it 'never shows a stored key, only that one is there' do
      set_up
      field = lane.at_css('#ai_finding_form [name=embedding_access_token]')
      expect(field['value']).to be_nil
      expect(field['placeholder']).to eq(text('ai_access.finding.form.key_kept'))
      expect(response.body).not_to include(wire.key('stored'))
    end

    it 'keeps the key out of the log of the request' do
      filter = ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters)
      expect(filter.filter('embedding_access_token' => 'sk-x')).to eq('embedding_access_token' => '[FILTERED]')
    end
  end

  # OpenAI and the other accounts a published package searches with (Embeddings::PlatformOffers).
  describe 'over the platform, without a key' do
    let(:credential) { create(:ai_credential, region: 'eu', access_token: wire.key('platform')) }
    let(:mistral) { create(:ai_credential, :openai_compatible, access_token: wire.key('mistral'), display_name: 'Mistral') }
    let(:estimate_path) { estimate_organisation_ai_search_access_path(organisation) }

    before do
      create(:ai_package, :offering_search, embedding_credential: credential)
      sign_in admin
    end

    def offer_mistral
      create(:ai_package, :offering_search, embedding_credential: mistral, embedding_model: 'mistral-embed', embedding_dims: 1024)
    end

    def form = lane.at_css('#ai_finding_form')

    def shown(node) = node.ancestors.push(node).none? { |parent| parent.respond_to?(:key?) && parent.key?('hidden') }

    def recipients(form) = form.css('.ai-access__flow dt').select { |name| shown(name) }.map { |name| name.text.strip }

    # What a browser would send with the form as it was drawn.
    def filled(form)
      form.css('input, select').reject { |field| field.key?('disabled') || field['name'].blank? }.each_with_object({}) do |field, sent|
        next if field['type'] == 'radio' && !field.key?('checked')

        sent[field['name']] = field.name == 'select' ? field.at_css('option[selected]')['value'] : field['value'].to_s
      end
    end

    it 'opens with it, says who gets the texts and what it takes, and sends exactly that' do
      drawn = form
      radio = drawn.at_css('[name=embedding_offer][checked]')
      expect(radio['value']).to match(/\A\h{64}\z/)
      expect(radio.parent.text).to include(text('ai_access.finding.form.via_platform'), text('ai_access.finding.form.platform_terms'))
      expect(recipients(drawn)).to eq(['Anthropic (Claude)', text('ai_access.finding.form.flow_platform', provider: 'OpenAI')])
      expect(shown(drawn.at_css('[name=embedding_access_token]'))).to be(false)
      expect(shown(drawn.at_css('#ai_finding_usage'))).to be(true)
      expect(drawn.at_css('turbo-frame#ai_finding_estimate')).to have_attributes(attributes: include('src', 'loading'))
      expect(response.body).not_to include(credential.id)

      patch path, params: filled(drawn).except('_method', 'authenticity_token')
      expect(response).to redirect_to(organisation_ai_settings_path(organisation))
      expect(organisation.reload).to have_attributes(embedding_credential_id: credential.id, embedding_access_token: nil)
      expect(wire.calls.map(&:last)).to include('platform')

      drawn = lane
      expect(drawn.at_css('.management-lane__head').text).to include(text('ai_access.finding.via_platform', provider: 'OpenAI (GPT)'))
      expect(drawn.at_css("a[href='#{path}'][data-turbo-method=delete]")['data-turbo-confirm']).to eq(text('ai_access.finding.form.remove_confirm_data_platform'))
      # The index of the stored one is there. Nothing more would be charged for it.
      expect(drawn.at_css('#ai_finding_usage')).to be_nil
      expect(drawn.at_css('[name=embedding_access_token]')['required']).to be_present
    end

    it 'lists another provider of the platform by its name, without a choice about a key' do
      offer_mistral
      drawn = form
      name = 'Mistral (api.mistral.ai)'
      option = drawn.at_css("[name=embedding_provider] option:contains('#{name}')")
      expect(drawn.css('[name=embedding_provider] option').map(&:text)).to eq(['OpenAI', name, text('ai_access.finding.form.compatible')])

      wire.dimensions = 1024
      patch path, params: { embedding_provider: option['value'], embedding_offer: option['value'] }
      expect(organisation.reload).to have_attributes(embedding_credential_id: mistral.id, embedding_model: 'mistral-embed', embedding_dims: 1024)
      expect(recipients(form)).to include(text('ai_access.finding.form.flow_platform', provider: name))
    end

    it 'keeps an own key at OpenAI open as the other way' do
      patch path, params: typed.merge(embedding_offer: '')
      expect(organisation.reload).to have_attributes(embedding_credential_id: nil, embedding_access_token: wire.key('typed'))
      drawn = form
      expect(drawn.at_css('[name=embedding_offer][checked]')['value']).to eq('')
      expect(recipients(drawn)).to eq(['Anthropic (Claude)', text('ai_access.finding.form.flow_own', provider: 'OpenAI')])
      expect(shown(drawn.at_css('#ai_finding_usage'))).to be(false)
    end

    it 'draws the form with the choice and the reason where the access does not answer' do
      choice = filled(form).slice('embedding_provider', 'embedding_offer')
      wire.status = '500 Internal Server Error'
      patch path, params: choice
      expect(response).to have_http_status(:unprocessable_content)
      expect(page.at_css('#ai_finding_problem').text.strip).to eq(text('services.actors.save_ai_search_access.offer_silent'))
      expect(page.at_css('[name=embedding_offer][checked]')['value']).to eq(choice['embedding_offer'])
      expect(organisation.reload).not_to be_ai_own_search_stored
    end

    # What the choice means for data protection has to be known in front of it and stay
    # readable afterwards, as it is for a package.
    it 'says where the provider sits and computes, before the choice and after it' do
      credential.update_columns(company_domicile: 'non_eu', region: 'us')
      place = text('ai_access.place', seat: text('ai_access.other'), processing: text('ai_access.other'))
      drawn = form
      said = drawn.css('.ai-access__flow dd').select { |entry| shown(entry) }.map { |entry| entry.text.squish }
      expect(said.grep(/\A#{Regexp.escape(place)}/).size).to eq(1)

      patch path, params: filled(drawn).except('_method', 'authenticity_token')
      stands = ->(shown) { shown.css('[data-finding] > p').map { |line| line.text.strip }.include?(place) }
      expect(stands.call(lane)).to be(true)

      patch path, params: typed.merge(embedding_offer: '')
      drawn = lane
      expect(drawn.at_css('.management-lane__head').text).to include(text('ai_access.own_at', provider: 'OpenAI (GPT)'))
      expect(stands.call(drawn)).to be(false)
    end

    it 'names no quota for one that takes none' do
      credential.update!(included_in_quota: false)
      drawn = form
      expect(drawn.text).to include(text('ai_access.finding.form.platform_terms_free'))
      expect(drawn.text).not_to include(text('ai_access.finding.form.platform_terms'))
      expect(drawn.at_css('#ai_finding_usage')).to be_nil
    end

    it 'keeps OpenAI in the list, reached with an own key alone, where no offer is left' do
      AiPackage.update_all(active: false)
      drawn = form
      expect(drawn.at_css('[name=embedding_provider] option[selected]').text).to eq('OpenAI')
      expect(drawn.css('[name=embedding_offer]')).to be_empty
      expect(drawn.text).not_to include(text('ai_access.finding.form.via_platform'))
      expect(shown(drawn.at_css('[name=embedding_access_token]'))).to be(true)
      expect(recipients(drawn)).to eq(['Anthropic (Claude)', 'OpenAI'])
    end

    it 'says beside a package that it rests, with a question of its own before it goes' do
      organisation.update!(Embeddings::PlatformOffers.call(organisation:).sole.columns)
      package = AiPackage.sole
      index = ActsAsTenant.with_tenant(organisation) { Embeddings::EnsureSpace.call(organisation:) }
      organisation.update!(ai_package: package, ai_package_tier_key: 'fast', active_embedding_space_id: index.id)
      drawn = lane
      expect(drawn.text).to include(text('ai_access.finding.resting_platform'))
      expect(drawn.at_css("a[href='#{path}'][data-turbo-method=delete]")['data-turbo-confirm']).to eq(text('ai_access.finding.resting_platform_confirm'))
    end

    describe 'the estimate' do
      let(:ledger) { instance_double(Lalabase::Llm::QuotaLedger, budget: 2000, remaining: 1500, hard_exhausted?: false) }

      def estimate(credits)
        result = Embeddings::SwitchEstimate::Result.new(records: 3, characters: 9, tokens: 3, credits:)
        allow(Embeddings::SwitchEstimate).to receive(:call).with(organisation:).and_return(result)
        allow_any_instance_of(Organisation).to receive(:ai_quota_ledger).and_return(ledger)
        get estimate_path
        page.at_css('turbo-frame#ai_finding_estimate').text.squish
      end

      it 'names the credits and the budget, and warns only where they may not be enough' do
        said = estimate(1150)
        expect(said).to match(/1[.,]150.*2[.,]000/)
        expect(said).not_to match(/1[.,]500/)
        # With the headroom the estimate is judged by, 1,154 no longer fits into 1,500.
        expect(estimate(1154)).to match(/1[.,]500/)
        expect(estimate(0)).to include(text('ai_access.finding.form.usage_nothing'))
      end

      it 'says that nothing starts this month where the quota is used up' do
        allow(ledger).to receive_messages(hard_exhausted?: true, remaining: 0)
        expect(estimate(10)).to include(text('ai_access.finding.form.usage_exhausted'))
      end
    end
  end

  # Whoever may open the page may write today. The door asks for the right to write all the same.
  it 'asks for the right to change, not for the right to look' do
    set_up
    sign_in admin
    allow_any_instance_of(AiSettingsPolicy).to receive(:update?).and_return(false)
    expect(lane).to be_present
    patch path, params: typed
    expect(response).to have_http_status(:redirect)
    delete path
    expect(organisation.reload.embedding_access_token).to eq(wire.key('stored'))
    expect(wire.calls).to be_empty
    get estimate_organisation_ai_search_access_path(organisation)
    expect(response).to have_http_status(:redirect)
  end

  AiAccessSenders::REFUSED.each do |sender, kind|
    it "shows nothing to #{sender}" do
      set_up
      sign_in(ai_access_person(kind, organisation)) if kind
      expect(lane).to be_nil
      expect(response).to have_http_status(:redirect)
      expect(response).not_to redirect_to(organisation_ai_settings_path(organisation))
    end

    it "neither asks nor stores anything for #{sender}" do
      sign_in(ai_access_person(kind, organisation)) if kind
      expect { patch path, params: typed }.not_to have_enqueued_job
      expect(response).to have_http_status(:redirect)
      expect(response).not_to redirect_to(organisation_ai_settings_path(organisation))
      expect(organisation.reload).not_to be_ai_own_search_stored
      expect(wire.calls).to be_empty
    end

    it "estimates nothing for #{sender}" do
      sign_in(ai_access_person(kind, organisation)) if kind
      expect(Embeddings::SwitchEstimate).not_to receive(:call)
      get estimate_organisation_ai_search_access_path(organisation)
      expect(response).to have_http_status(:redirect)
    end

    it "removes nothing for #{sender}" do
      set_up
      sign_in(ai_access_person(kind, organisation)) if kind
      delete path
      expect(response).to have_http_status(:redirect)
      expect(organisation.reload).to be_ai_own_search_stored
      expect(ActsAsTenant.without_tenant { Activity.where(action: AiProtocolActions::SEARCH_ACCESS_CHANGED) }).to be_empty
    end
  end
end
