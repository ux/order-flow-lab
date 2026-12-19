require_relative '../../script/agent_workflow'

RSpec.describe AgentWorkflow do
  describe '.route_for' do
    [
      ['cross_component', 'high', true, 'human'],
      ['architectural', 'medium', false, 'human'],
      ['local', 'medium', false, 'implement_and_review'],
      ['local', 'high', false, 'implement_and_review'],
      ['cross_component', 'low', false, 'implement_and_review'],
      ['local', 'low', false, 'implement']
    ].each do |scope, risk, clarification, route|
      it "selects #{route} for #{scope} scope, #{risk} risk, and requires_clarification=#{clarification}" do
        assessment = { 'scope' => scope, 'risk' => risk, 'requires_clarification' => clarification }

        expect(described_class.route_for(assessment)).to eq(route)
      end
    end
  end

  describe '.main' do
    subject(:status) { described_class.main(arguments) }

    let(:task) { 'Change the "order" workflow' }
    let(:arguments) { [task] }
    let(:risk) { 'medium' }
    let(:clarification) { false }
    let(:assessment) do
      { 'scope' => 'local', 'risk' => risk, 'requires_clarification' => clarification, 'reason' => 'Test assessment' }
    end
    let(:success) { instance_double(Process::Status, success?: true) }
    let(:assessment_paths) { [] }

    def expect_codex(sandbox, *options, prompt:, &implementation)
      expect(Open3).to receive(:capture3).with(
        'codex', '--ask-for-approval', 'never', 'exec', '--sandbox', sandbox,
        '--no-subagents', '--disable', 'multi_agent_v2', '--cd', File.expand_path('../..', __dir__),
        *options, '-', stdin_data: prompt, &implementation
      ).ordered
    end

    before do
      expect_codex('read-only', '--output-schema', kind_of(String), '--output-last-message', kind_of(String),
                   prompt: include(JSON.generate(task))) do |*args|
        output_path = args.fetch(args.index('--output-last-message') + 1)
        assessment_paths << output_path
        File.write(output_path, JSON.generate(assessment))
        ['', '', success]
      end
    end

    it 'only reports the assessment and route by default' do
      expected = assessment.merge('route' => 'implement_and_review')
      expect { expect(status).to eq(0) }.to output(satisfy { |json| JSON.parse(json) == expected }).to_stdout
    end

    context 'with --execute' do
      let(:arguments) { ['--execute', task] }
      let(:failure) { instance_double(Process::Status, success?: false, to_s: 'exit 1') }

      def expect_implementation
        expect_codex('workspace-write', prompt: include('Implement the task', JSON.generate(task)))
      end

      def expect_review
        expect_codex('read-only', prompt: satisfy do |prompt|
          prompt.include?('Independently review the actual workspace changes') &&
            prompt.include?(JSON.generate(task)) && !prompt.include?('Implementation summary')
        end)
      end

      context 'when the route is human' do
        let(:clarification) { true }

        it 'only reports the assessment' do
          expect { expect(status).to eq(0) }.to output(satisfy { |json| JSON.parse(json)['route'] == 'human' }).to_stdout
        end
      end

      context 'when the assessment is invalid' do
        let(:risk) { 'unknown' }

        it 'stops before running any execution session' do
          expect { expect(status).to eq(1) }.to output(/Invalid assessment output/).to_stderr.and output('').to_stdout
        end
      end

      context 'when the route is implement' do
        let(:risk) { 'low' }
        let(:arguments) { [task, '--execute'] }

        it 'runs implementation in a workspace-write session' do
          expect_implementation.and_return(["Implementation summary\n", '', success])

          expect { expect(status).to eq(0) }.to output("Implementation summary\n").to_stderr
            .and output(satisfy { |json| JSON.parse(json)['route'] == 'implement' }).to_stdout
        end
      end

      it 'reviews the workspace in a fresh read-only session after implementation' do
        expect_implementation.and_invoke(lambda do |*|
          expect(File).not_to exist(File.dirname(assessment_paths.fetch(0)))
          ["Implementation summary\n", '', success]
        end)
        expect_review.and_return(["Review findings\n", '', success])

        expect { expect(status).to eq(0) }.to output("Implementation summary\nReview findings\n").to_stderr
          .and output(satisfy { |json| JSON.parse(json)['route'] == 'implement_and_review' }).to_stdout
      end

      it 'stops before review when implementation fails' do
        expect_implementation.and_return(['', 'Implementation error', failure])

        expect { expect(status).to eq(1) }.to output("Codex implementation failed (exit 1).\nImplementation error\n").to_stderr
          .and output(/"route": "implement_and_review"/).to_stdout
      end

      it 'stops when review fails' do
        expect_implementation.and_return(['', '', success])
        expect_review.and_return(['', 'Review error', failure])

        expect { expect(status).to eq(1) }.to output("Codex review failed (exit 1).\nReview error\n").to_stderr
          .and output(/"route": "implement_and_review"/).to_stdout
      end
    end
  end
end
