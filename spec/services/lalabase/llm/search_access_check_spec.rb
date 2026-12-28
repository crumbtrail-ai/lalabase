# frozen_string_literal: true

require 'rails_helper'

# What:  the question in front of storing an own access for finding content: which typed
#        access is asked, with which key, and what the answer turns into.
# Why:   whatever is stored here receives the texts of the whole organisation, and a
#        stored key must never travel to an address it was not stored for.
# How:   the real SDK up to the request (ChatWire); the recorder knows the host, the path,
#        the model and which key was sent.
RSpec.describe Lalabase::Llm::SearchAccessCheck, :chat_wire, :ci_guard do
  let(:organisation) { create(:organisation, ai_provider: 'anthropic', ai_access_token: wire.key('chat'), preferred_chat_model: 'claude-test') }
  let(:compatible) do
    { embedding_provider: 'openai_compatible', embedding_access_token: wire.key('typed'),
      embedding_api_base: 'https://ki.example.com/v1', embedding_model: 'bge-m3' }
  end

  def check(**params) = described_class.call(organisation:, params:)

  def refusal(**)
    check(**)
    nil
  rescue described_class::Refused => e
    e.code
  end

  def store(**columns)
    organisation.update!(embedding_provider: 'openai', embedding_access_token: wire.key('stored'), **columns)
    organisation.reload
  end

  def store_compatible
    store(embedding_provider: 'openai_compatible', embedding_api_base: 'https://ki.example.com/v1', embedding_model: 'bge-m3', embedding_dims: 1024)
  end

  describe 'what is asked' do
    it 'asks OpenAI once with the typed key and hands back what to store, without storing it' do
      access = check(embedding_provider: 'openai', embedding_access_token: " #{wire.key('typed')} ")

      expect(wire.calls).to eq([['POST', 'api.openai.com', '/v1/embeddings', 'text-embedding-3-small', 'typed']])
      expect(access.columns).to eq(embedding_credential_id: nil, embedding_provider: 'openai', embedding_access_token: wire.key('typed'), embedding_api_base: nil,
                                   embedding_organization_id: nil, embedding_model: nil, embedding_dims: 1536)
      expect(organisation.reload).not_to be_ai_own_search_stored
    end

    it 'asks another service at its own address and takes the length from its answer' do
      wire.dimensions = 1024
      access = check(**compatible)

      expect(wire.calls).to eq([['POST', 'ki.example.com', '/v1/embeddings', 'bge-m3', 'typed']])
      expect(access.columns).to include(embedding_provider: 'openai_compatible', embedding_api_base: 'https://ki.example.com/v1',
                                        embedding_model: 'bge-m3', embedding_dims: 1024)
    end

    it 'takes nothing along that was typed for the other provider' do
      access = check(**compatible, embedding_provider: 'openai')
      expect(wire.calls.map(&:second)).to eq(['api.openai.com'])
      expect(access.columns).to include(embedding_api_base: nil, embedding_model: nil)
    end

    # Our own access for OpenAI may have filled the index of that name before. It belongs
    # to that access, so the own key gets the next length.
    describe 'where another access holds the index of that name' do
      let(:openai) { { embedding_provider: 'openai', embedding_access_token: wire.key('typed') } }

      def held(*lengths)
        credential = create(:ai_credential, provider: 'openai')
        ActsAsTenant.with_tenant(organisation) do
          lengths.each { |dims| create(:embedding_space, organisation:, ai_credential_id: credential.id, embedding_dims: dims) }
        end
      end

      it 'takes the next length' do
        held(1536)
        wire.dimensions = 1024
        expect(check(**openai).columns).to include(embedding_dims: 1024)
        expect(wire.requested_dimensions).to eq([1024])
      end

      it 'refuses when every length is taken' do
        held(1536, 1024, 768)
        expect(refusal(**openai)).to eq(:conflict)
        expect(wire.calls).to be_empty
      end
    end
  end

  describe 'a key that is left blank' do
    it 'keeps the stored one for the same recipient and does not write it again' do
      store_compatible
      wire.dimensions = 1024
      access = check(**compatible, embedding_access_token: '')
      expect(wire.calls.map(&:last)).to eq(['stored'])
      expect(access.columns).not_to have_key(:embedding_access_token)
      expect(access.columns).to include(embedding_model: 'bge-m3', embedding_dims: 1024)
    end

    { 'another address' => { embedding_api_base: 'https://other.example.com/v1' },
      'another provider' => { embedding_provider: 'openai' } }.each do |what, change|
      it "never sends the stored one to #{what}" do
        store_compatible
        expect(refusal(**compatible, embedding_access_token: '', **change)).to eq(:token_reentry_required)
        expect(wire.calls).to be_empty
      end
    end

    it 'is refused where none is stored' do
      expect(refusal(**compatible, embedding_access_token: ' ')).to eq(:missing_key)
      expect(wire.calls).to be_empty
    end

    it 'is refused where the stored one cannot be read any more' do
      store_compatible
      Organisation.where(id: organisation.id).update_all("embedding_access_token = 'no ciphertext'")
      organisation.reload
      expect(refusal(**compatible, embedding_access_token: '')).to eq(:missing_key)
      expect(wire.calls).to be_empty
    end
  end

  # The columns name the index. One that is written differently although nothing moved would
  # leave the index behind, one that is not written although something moved would keep it.
  describe 'what stays of the stored access' do
    let(:openai) { { embedding_provider: 'openai', embedding_access_token: '' } }

    it 'asks with the stored length and keeps it, and the model that is written out' do
      store(embedding_model: 'text-embedding-3-small', embedding_dims: 1024)
      wire.dimensions = 1024
      expect(check(**openai).columns).to include(embedding_model: 'text-embedding-3-small', embedding_dims: 1024)
      expect(wire.requested_dimensions).to eq([1024])
    end

    it 'leaves a model and a length that were never written out unset' do
      store
      expect(check(**openai).columns).to include(embedding_model: nil, embedding_dims: nil)
    end

    it 'counts a stored empty address as none' do
      store
      organisation.update_columns(embedding_api_base: '')
      expect(refusal(**openai)).to be_nil
      expect(wire.calls.map { |call| call.values_at(1, 4) }).to eq([%w[api.openai.com stored]])
    end

    it 'leaves the length of another service unset where it was and the standard one came back' do
      store_compatible
      organisation.update_columns(embedding_dims: nil)
      expect(check(**compatible).columns).to include(embedding_model: 'bge-m3', embedding_dims: nil)
    end

    it 'stores the length that came back where it is another one' do
      store_compatible
      wire.dimensions = 768
      expect(check(**compatible).columns).to include(embedding_model: 'bge-m3', embedding_dims: 768)
    end

    it 'stores another model of the same service, also with vectors of the same length' do
      store_compatible
      wire.dimensions = 1024
      access = check(**compatible, embedding_access_token: '', embedding_model: 'e5-large')
      expect(wire.calls.map { |call| call.values_at(3, 4) }).to eq([%w[e5-large stored]])
      expect(access.columns).to include(embedding_model: 'e5-large', embedding_dims: 1024)
    end

    it 'takes the account at the provider along for the same recipient only' do
      store(embedding_organization_id: 'org-1')
      expect(check(**openai).columns).to include(embedding_organization_id: 'org-1')
      expect(check(**compatible).columns).to include(embedding_organization_id: nil)
    end
  end

  # Nobody types a key or an address here: the form names an offer of this moment.
  describe 'an access of the platform' do
    let(:credential) { create(:ai_credential, region: 'eu', access_token: wire.key('platform')) }
    let!(:package) { create(:ai_package, :offering_search, embedding_credential: credential) }
    let(:offer) { Embeddings::PlatformOffers.call(organisation:).sole }
    let(:chosen) { { embedding_provider: offer.choice, embedding_offer: offer.key } }

    it 'is asked with its own key and hands back what to store, without a key of the organisation' do
      access = check(**chosen, embedding_access_token: wire.key('typed'), embedding_api_base: 'https://ki.example.com/v1', embedding_model: 'bge-m3')

      expect(wire.calls).to eq([['POST', 'api.openai.com', '/v1/embeddings', 'text-embedding-3-small', 'platform']])
      expect(access.columns).to eq(embedding_credential_id: credential.id, embedding_provider: 'openai', embedding_model: 'text-embedding-3-small',
                                   embedding_dims: 1536, embedding_access_token: nil, embedding_api_base: nil, embedding_organization_id: nil)
      expect(organisation.reload).not_to be_ai_own_search_stored
    end

    # What the form said about it (who gets the texts, whether it counts) is no longer true.
    {
      'that nobody made' => ->(_) { { embedding_offer: 'f' * 64 } },
      'by the id of its credential' => ->(spec) { { embedding_offer: spec.credential.id } },
      'beside another provider' => ->(_) { { embedding_provider: 'openai_compatible' } },
      'whose package was withdrawn' => ->(spec) { spec.package.update!(active: false) && {} },
      'whose credential was switched off' => ->(spec) { spec.credential.update_columns(enabled: false) && {} },
      'that goes by another name now' => ->(spec) { spec.credential.update!(display_name: 'Somebody else') && {} },
      'that counts towards the quota now' => ->(spec) { spec.credential.update!(included_in_quota: false) && {} }
    }.each do |what, change|
      it "is refused for an offer #{what}, and nobody is asked" do
        typed = chosen
        expect(refusal(**typed, **change.call(self))).to eq(:offer_gone)
        expect(wire.calls).to be_empty
      end
    end

    it 'says of one that does not answer only that, never the words of the provider' do
      wire.status = '401 Unauthorized'
      wire.on_request = ->(_) { { error: { message: 'words about our account', type: 'invalid_request_error' } } }
      allow(Rails.logger).to receive(:error)
      expect { check(**chosen) }.to raise_error(described_class::Refused, I18n.t('services.actors.save_ai_search_access.offer_silent'))
      expect(Rails.logger).to have_received(:error).with(satisfy { |line| line.include?(credential.id) && line.exclude?('words') })
    end

    it 'is refused with vectors of another length than its index holds' do
      wire.dimensions = 768
      expect(refusal(**chosen)).to eq(:offer_silent)
    end

    # The row carries the same provider and no address, as an own key at OpenAI would.
    it 'leaves no key behind that a blank field could keep' do
      organisation.update!(offer.columns)
      expect(refusal(embedding_provider: 'openai', embedding_access_token: '')).to eq(:missing_key)
      expect(wire.calls).to be_empty
    end

    # The length in the row is the one of another account's index.
    it 'hands no length on to an own key at the same provider' do
      organisation.update!(offer.columns.merge(embedding_dims: 1024))
      check(embedding_provider: 'openai', embedding_access_token: wire.key('typed'))
      expect(wire.calls.map(&:last)).to eq(['typed'])
      expect(wire.requested_dimensions).not_to include(1024)
    end

    it 'makes room for an own key, which gets an index of its own length' do
      organisation.update!(offer.columns)
      ActsAsTenant.with_tenant(organisation) { Embeddings::EnsureSpace.call(organisation:) }
      wire.dimensions = 1024
      access = check(embedding_provider: 'openai', embedding_access_token: wire.key('typed'))
      expect(wire.calls.map(&:last)).to eq(['typed'])
      expect(access.columns).to include(embedding_credential_id: nil, embedding_access_token: wire.key('typed'), embedding_dims: 1024)
    end
  end

  # Nothing leaves the server for any of these.
  {
    'a provider without a model for it' => [{ embedding_provider: 'anthropic' }, :unknown_provider],
    'no provider' => [{ embedding_provider: '' }, :unknown_provider],
    'our own Vertex access' => [{ embedding_provider: 'vertex_ai' }, :unknown_provider],
    'an address without encryption' => [{ embedding_api_base: 'http://ki.example.com/v1' }, :api_base_not_https],
    'an address with credentials' => [{ embedding_api_base: 'https://me:secret@ki.example.com/v1' }, :api_base_not_https],
    'an address with parameters' => [{ embedding_api_base: 'https://ki.example.com/v1?key=1' }, :api_base_not_https],
    'a text that is no address' => [{ embedding_api_base: 'https://ki example' }, :api_base_not_https],
    'the server itself' => [{ embedding_api_base: 'https://localhost/v1' }, :api_base_not_public],
    'an address of the inner network' => [{ embedding_api_base: 'https://10.0.0.5/v1' }, :api_base_not_public],
    'no address' => [{ embedding_api_base: '' }, :incomplete],
    'no model' => [{ embedding_model: '' }, :incomplete],
    'a list in the place of the model' => [{ embedding_model: ['bge-m3'] }, :unreadable],
    'a control character' => [{ embedding_model: "bge\u0000m3" }, :unreadable],
    'a text without end' => [{ embedding_model: 'x' * 501 }, :unreadable],
    'bytes that are no text' => [{ embedding_model: "bge\xFF" }, :unreadable],
    'a form without the address' => [{ embedding_api_base: nil }, :incomplete],
    'a form without the model' => [{ embedding_model: nil }, :incomplete],
    'a form without the provider' => [{ embedding_provider: nil }, :unknown_provider],
    'an address with a fragment' => [{ embedding_api_base: 'https://ki.example.com/v1#a' }, :api_base_not_https],
    'an OpenAI key one character too short' => [{ embedding_provider: 'openai', embedding_access_token: "sk-#{'x' * 17}" }, :unusable_key],
    'a long OpenAI key without its prefix' => [{ embedding_provider: 'openai', embedding_access_token: 'x' * 60 }, :unusable_key],
    'an OpenAI key that is none' => [{ embedding_provider: 'openai', embedding_access_token: 'abc' }, :unusable_key]
  }.each do |what, (change, code)|
    it "refuses #{what} as #{code} and asks nobody" do
      expect(refusal(**compatible, **change)).to eq(code)
      expect(wire.calls).to be_empty
    end
  end

  # The other side of each limit above.
  {
    'a model name of 500 characters' => { embedding_model: 'x' * 500 },
    'a short key for another service' => { embedding_access_token: 'k' },
    'an OpenAI key of 21 characters' => { embedding_provider: 'openai', embedding_access_token: "sk-#{'x' * 18}" },
    'an OpenAI key that starts with org-' => { embedding_provider: 'openai', embedding_access_token: "org-#{'x' * 40}" }
  }.each do |what, change|
    it "takes #{what}" do
      expect(refusal(**compatible, **change)).to be_nil
      expect(wire.calls.size).to eq(1)
    end
  end

  it 'refuses a name that leads into the inner network' do
    resolve_names('ki.example.com' => ['203.0.113.10', '10.0.0.5'])
    expect(refusal(**compatible)).to eq(:api_base_not_public)
    expect(wire.calls).to be_empty
  end

  it 'refuses vectors of a length no index here can hold and names the length' do
    wire.dimensions = 384
    expect { check(**compatible) }.to raise_error(described_class::Refused, /384/)
  end

  describe 'a provider that refuses' do
    let(:openai) { { embedding_provider: 'openai', embedding_access_token: wire.key('typed') } }

    before { wire.on_request = ->(_) { { error: { message: 'words of the provider', type: 'invalid_request_error' } } } }

    { '401 Unauthorized' => :key_rejected, '429 Too Many Requests' => :rate_limited, '400 Bad Request' => :refused,
      '500 Internal Server Error' => :not_reachable }.each do |status, code|
      it "names #{status} of OpenAI as #{code}" do
        wire.status = status
        expect(refusal(**openai)).to eq(code)
      end
    end

    it 'shows the words of OpenAI' do
      wire.status = '400 Bad Request'
      expect { check(**openai) }.to raise_error(described_class::Refused, /words of the provider/)
    end

    # An address somebody typed could point anywhere. What answers there must neither
    # reach the page nor the log.
    ['401 Unauthorized', '400 Bad Request', '500 Internal Server Error'].each do |status|
      it "says of another service with #{status} only that it did not answer as expected" do
        wire.status = status
        allow(Rails.logger).to receive(:error)
        expect { check(**compatible) }.to raise_error(described_class::Refused, I18n.t('services.actors.save_ai_search_access.not_reachable'))
        expect(Rails.logger).to have_received(:error).with(satisfy { |line| line.include?(organisation.id) && line.exclude?('words of') })
      end
    end
  end

  it 'has a sentence for every refusal in both languages' do
    codes = File.read(Rails.root.join('app/services/lalabase/llm/search_access_check.rb')).scan(/refuse!\(:(\w+)/).flatten.uniq |
            File.read(Rails.root.join('app/services/actors/save_ai_search_access.rb')).scan(/reject!\(:(\w+)/).flatten
    expect(codes.size).to be > 10
    %i[de en].product(codes).each { |locale, code| expect(I18n.exists?("#{described_class::ERROR_SCOPE}.#{code}", locale)).to be(true), "#{locale} #{code}" }
  end
end
