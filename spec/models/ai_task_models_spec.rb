# frozen_string_literal: true

require 'rails_helper'

# What:  which model an AI area of an own access asks.
# Why:   the requests, the page and the connection check all ask here. An answer that is
#        wrong for one area sends its texts to a model nobody chose.
RSpec.describe AiTaskModels do
  let(:organisation) { build(:organisation, preferred_chat_model: 'standard', ai_task_models: { 'chat' => 'own', 'ticket_summary' => '' }) }

  it 'takes the model of the area, else the standard one' do
    expect(described_class.model_for(organisation, :chat)).to eq('own')
    expect(described_class.model_for(organisation, 'ticket_summary')).to eq('standard')
    expect(described_class.model_for(organisation, :meeting_summary)).to eq('standard')
  end

  it 'has no model where neither is named' do
    organisation.preferred_chat_model = ''
    expect(described_class.model_for(organisation, :meeting_summary)).to be_nil
    expect(described_class.in_use(organisation)).to eq('own' => :chat)
  end

  it 'reads no choice for an area that offers none' do
    described_class::WITHOUT_CHOICE.each do |feature|
      organisation.ai_task_models = { feature.to_s => 'smuggled' }
      expect(described_class.model_for(organisation, feature)).to eq('standard')
    end
  end

  it 'survives a column that holds no areas' do
    organisation.ai_task_models = nil
    expect(described_class.model_for(organisation, :chat)).to eq('standard')
  end

  it 'names every model in use once, with the first area it serves' do
    expect(described_class.in_use(organisation)).to eq('own' => :chat, 'standard' => described_class.areas.without(:chat).first)
  end

  describe '.clean' do
    it 'takes a name of the full length without its edges' do
      name = 'x' * described_class::NAME_LIMIT
      expect(described_class.clean(" #{name} ")).to eq(name)
    end

    [nil, 1, ['a'], "a\xFF", "a\u0000b", 'x' * (described_class::NAME_LIMIT + 1)].each do |value|
      it "takes no #{value.inspect.truncate(20)}" do
        expect(described_class.clean(value)).to be_nil
      end
    end
  end
end
