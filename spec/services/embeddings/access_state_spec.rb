# frozen_string_literal: true

require 'rails_helper'

# What:  the one word the page of the AI access says about "Inhalte finden".
# Why:   "ready" over an empty index would tell an admin that the AI can look things up
#        while it finds nothing, and "working" for ever hides a run that died.
RSpec.describe Embeddings::AccessState do
  let(:organisation) { create(:organisation, ai_enabled: true) }

  def set_up(**)
    organisation.update!(embedding_provider: 'openai', embedding_access_token: "sk-own-#{'x' * 24}", **)
  end

  def tenant(&) = ActsAsTenant.with_tenant(organisation, &)

  # The index the own access reads and writes.
  def index(**)
    tenant { create(:embedding_space, organisation:, access_token: organisation.embedding_access_token, **) }
      .tap { |space| organisation.update_columns(active_embedding_space_id: space.id) }
  end

  def text(found: false)
    tenant do
      symbol = create(:code_symbol, organisation:)
      create(:content_embedding, embeddable: symbol, organisation:) if found
    end
  end

  def note(**)
    tenant { create(:note, organisation:, project: create(:project, organisation:), create_embeddings: true, **) }
  end

  def result(**) = described_class.call(organisation: organisation.reload, **)

  it 'is missing without an access, and names nobody' do
    expect(result).to have_attributes(state: :missing, recipient: nil, own: false, missing?: true, set_up?: false)
  end

  it 'names the recipient of an own access and that it is an own one' do
    set_up
    index
    expect(result).to have_attributes(state: :ready, recipient: 'OpenAI (GPT)', own: true, set_up?: true)
  end

  it 'is broken with a key that cannot be read' do
    set_up
    Organisation.where(id: organisation.id).update_all("embedding_access_token = 'no ciphertext'")
    expect(result.state).to eq(:broken)
  end

  it 'waits while the AI is switched off' do
    set_up
    organisation.update!(ai_enabled: false)
    expect(result.state).to eq(:waiting)
  end

  it 'leaves the words to the review of the operator' do
    set_up
    expect(result(overview: instance_double(Embeddings::Lifecycle::Review::Overview)).state).to eq(:reviewed)
  end

  it 'is ready once every text is in the index' do
    set_up
    index
    text(found: true)
    expect(result.state).to eq(:ready)
  end

  it 'works while records wait, also beside a failed one' do
    set_up
    index
    note(embeddings_creation_flag: nil)
    note(embedding_creation_error: 'boom')
    expect(result.state).to eq(:working)
  end

  it 'says that some texts failed once nothing is left to do' do
    set_up
    index
    note(embeddings_creation_flag: true, embedding_creation_error: 'boom')
    expect(result.state).to eq(:partial)
  end

  # The records count as done: their vectors belonged to the access before.
  it 'works while a new index is filled although no record waits' do
    set_up
    index
    text
    expect(result.state).to eq(:working)
  end

  it 'works before the run has made the index' do
    set_up
    text
    expect(result.state).to eq(:working)
  end

  it 'says that texts are missing once no run can be left' do
    set_up
    index(updated_at: 13.hours.ago)
    text
    expect(result.state).to eq(:partial)
  end

  it 'does not judge the index of a package by it' do
    set_up
    organisation.update!(ai_package: create(:ai_package, :with_tiers, active: true))
    text
    expect(result).to have_attributes(own: false)
    expect(result.state).not_to eq(:partial)
  end
end
