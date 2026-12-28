# frozen_string_literal: true

require 'rails_helper'

# What:  which accesses of the platform an organisation can choose for "Inhalte finden".
# Why:   publishing a package is all an operator does for it, so this list decides whose
#        account the texts of an organisation go to, and who pays for it.
RSpec.describe Embeddings::PlatformOffers, :ci_guard do
  let(:organisation) { create(:organisation) }
  let(:credential) { create(:ai_credential, region: 'eu', display_name: 'OpenAI EU') }

  def publish(credential, **) = create(:ai_package, :offering_search, embedding_credential: credential, **)

  def compatible(name) = create(:ai_credential, :openai_compatible, display_name: name)

  # As the pages name them.
  let(:openai) { 'OpenAI (GPT) – OpenAI EU' }
  let(:mistral) { 'Mistral (api.mistral.ai)' }

  def offers = described_class.call(organisation: Organisation.find(organisation.id))

  it 'offers what a published package searches with, and nothing else' do
    publish(credential)
    create(:ai_package, embedding_credential: compatible('Draft'))
    create(:ai_credential, :active, display_name: 'Default without a package')

    offer = offers.sole
    expect(offer).to have_attributes(recipient: openai, credential:, choice: 'openai', native?: true, counted?: true)
    expect(offer.columns).to eq(embedding_credential_id: credential.id, embedding_provider: 'openai', embedding_model: 'text-embedding-3-small', embedding_dims: 1536)
  end

  it 'names one recipient once, in the order of the packages, and lets every other provider stand for itself' do
    publish(credential, position: 2)
    publish(create(:ai_credential, region: 'eu', display_name: 'OpenAI EU'), position: 3)
    publish(compatible('Mistral'), embedding_model: 'mistral-embed', embedding_dims: 1024, position: 1)

    open = offers
    expect(open.map(&:recipient)).to eq([mistral, openai])
    expect(open.first).to have_attributes(native?: false, choice: open.first.key)
  end

  # A new provider that computes vectors belongs in this list, and in the question whether an
  # own key stands beside it: only OpenAI has one.
  it 'offers every provider that computes vectors, and the choice about a key at OpenAI alone' do
    openai_compatible = compatible('Mistral')
    google = create(:ai_credential, :google, region: 'eu')
    publish(credential)
    publish(openai_compatible, embedding_model: 'mistral-embed', embedding_dims: 1024)
    publish(google, embedding_model: 'gemini-embedding-001', embedding_dims: 768)

    expect(offers.map { |offer| offer.credential.provider }).to match_array(AiCredential.embedding_capable_providers)
    expect(offers.select(&:native?).map(&:credential)).to eq([credential])
    expect(offers.reject(&:native?)).to all(satisfy { |offer| offer.choice == offer.key })
  end

  {
    'is switched off' => ->(credential, _) { credential.update_columns(enabled: false) },
    'is for the chat alone' => ->(credential, _) { credential.update_columns(purpose: 'chat') },
    'has no key' => ->(credential, _) { credential.update_columns(access_token: '') },
    'no package searches with' => ->(_, package) { package.update_columns(embedding_credential_id: nil) }
  }.each do |what, change|
    it "offers none that #{what}" do
      package = publish(credential)
      expect { change.call(credential, package) }.to change { offers.size }.from(1).to(0)
    end
  end

  # A choice made in front of other terms must not be taken for this one.
  it 'names an offer by everything the form says about it, and never by the credential' do
    package = publish(credential)
    keys = [offers.sole.key]
    expect(keys.first).to match(/\A\h{64}\z/)
    expect(offers.sole.key).to eq(keys.first)

    Prosopite.pause do
      [-> { credential.update!(display_name: 'Another name') }, -> { credential.update!(included_in_quota: false) },
       -> { package.update!(embedding_dims: 768) }, -> { package.update!(embedding_credential: create(:ai_credential, region: 'eu', display_name: 'Another name')) },
       -> { package.embedding_credential.update_columns(company_domicile: 'non_eu') }, -> { package.embedding_credential.update_columns(region: 'us') }]
        .each { |change| change.call && keys << offers.sole.key }
    end
    expect(keys.uniq.size).to eq(7)
  end

  it 'says where the provider sits and computes as far as the operator recorded it' do
    publish(credential)
    expect(offers.sole).to have_attributes(seat: nil, processing: true)
    credential.update_columns(company_domicile: 'non_eu', region: 'us')
    expect(offers.sole).to have_attributes(seat: false, processing: false)
    credential.update_columns(company_domicile: 'eu', region: nil)
    expect(offers.sole).to have_attributes(seat: true, processing: nil)
  end

  describe 'the one an organisation has chosen' do
    before do
      publish(compatible('Mistral'), embedding_model: 'mistral-embed', embedding_dims: 1024, position: 1)
      @package = publish(credential, position: 2)
      organisation.update!(offers.last.columns)
    end

    it 'comes first and stays when its package is withdrawn' do
      expect(offers.map(&:recipient)).to eq([openai, mistral])
      @package.update!(active: false)
      expect(offers.map(&:recipient)).to eq([openai, mistral])
      expect(offers.first.columns).to include(embedding_credential_id: credential.id, embedding_dims: 1536)
    end

    it 'keeps its own model and length when the package moves on' do
      @package.update!(embedding_dims: 768)
      expect(offers.map { |offer| offer.columns[:embedding_dims] }).to eq([1536, 1024])
    end

    it 'is offered to nobody else' do
      @package.update!(active: false)
      expect(described_class.call(organisation: create(:organisation)).map(&:recipient)).to eq([mistral])
    end

    # The operator's review compares packages, so a first search over the platform is one there.
    it 'is the only one where the operator has taken charge of the indexes' do
      allow(Embeddings::Installation).to receive(:installed?).and_return(true)
      expect(offers.map(&:recipient)).to eq([openai])
      expect(described_class.call(organisation: create(:organisation))).to be_empty
    end
  end
end
