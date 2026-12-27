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
      expect(access.columns).to eq(embedding_provider: 'openai', embedding_access_token: wire.key('typed'), embedding_api_base: nil,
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
    'an OpenAI key that is none' => [{ embedding_provider: 'openai', embedding_access_token: 'abc' }, :unusable_key]
  }.each do |what, (change, code)|
    it "refuses #{what} as #{code} and asks nobody" do
      expect(refusal(**compatible, **change)).to eq(code)
      expect(wire.calls).to be_empty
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
