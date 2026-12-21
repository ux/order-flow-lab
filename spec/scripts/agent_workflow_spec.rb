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
    let(:failure) { instance_double(Process::Status, success?: false, exitstatus: 7, to_s: 'exit 7') }

    def workflow_result(route, attempts: [], failure: nil, assessed: true)
      expected = { assessment: assessed ? assessment : nil, route: route, attempts: attempts }
      expected[:failure] = failure if failure
      output(satisfy { |json| JSON.parse(json) == JSON.parse(JSON.generate(expected)) }).to_stdout
    end

    def expect_codex(sandbox, *options, prompt:, &implementation)
      expect(Open3).to receive(:capture3).with(
        'codex', '--ask-for-approval', 'never', 'exec', '--sandbox', sandbox,
        '--no-subagents', '--disable', 'multi_agent_v2', '--cd', File.expand_path('../..', __dir__),
        *options, '-', stdin_data: prompt, &implementation
      ).ordered
    end

    def expect_structured_response(response, prompt:, process_status: success, sandbox: 'read-only')
      expect_codex(sandbox, '--output-schema', kind_of(String), '--output-last-message', kind_of(String),
                   prompt: prompt) do |*args|
        schema_path, _, output_path = args.drop(args.index('--output-schema') + 1)
        yield schema_path if block_given?
        File.write(output_path, response) if response
        ['Codex transcript', '', process_status]
      end
    end

    def expect_assessment(&block)
      expect_structured_response(JSON.generate(assessment), prompt: include(JSON.generate(task)), &block)
    end

    it 'only reports the assessment and route by default' do
      expect_assessment

      expect { expect(status).to eq(0) }.to workflow_result('implement_and_review')
    end

    [[], ['  '], %w[--execute], %w[--execute task --execute]].each do |invalid_arguments|
      it "rejects #{invalid_arguments.inspect} before spawning a subprocess" do
        expect(Open3).not_to receive(:capture3)

        usage = 'Usage: ruby script/agent_workflow.rb [--execute] "Task description"'
        expect { expect(described_class.main(invalid_arguments)).to eq(1) }.to output("#{usage}\n").to_stderr
          .and workflow_result(nil, assessed: false, failure: { stage: 'arguments', exit_code: 1 })
      end
    end

    context 'with an option-looking task' do
      let(:task) { '--unknown' }

      it 'passes the task through to assessment' do
        expect_assessment

        expect { expect(status).to eq(0) }.to workflow_result('implement_and_review')
      end
    end

    it 'propagates the status of a terminated assessment process' do
      terminated = instance_double(Process::Status, success?: false, exitstatus: nil, termsig: 15, to_s: 'SIGTERM')
      expect_structured_response(nil, prompt: include(JSON.generate(task)), process_status: terminated)

      expect { expect(status).to eq(143) }.to output("codex exec failed (SIGTERM).\n").to_stderr
        .and workflow_result(nil, assessed: false, failure: { stage: 'assessment', exit_code: 143 })
    end

    context 'with --execute' do
      let(:arguments) { ['--execute', task] }
      let(:summary) { "Implementation summary\n" }
      let(:implementation_attempt) { { summary: summary, disagreements: [] } }
      let(:verified_attempt) { implementation_attempt.merge(verification: { exit_code: 0 }) }
      let(:non_blocking) do
        { 'severity' => 'non_blocking', 'message' => 'Clarify the name', 'evidence' => 'orders.rb:12' }
      end

      def expect_implementation
        expect_codex('workspace-write', prompt: include('Implement the task', JSON.generate(task)))
      end

      def expect_verification
        expect(Open3).to receive(:capture3).with('bundle', 'exec', 'rspec', chdir: File.expand_path('../..', __dir__)).ordered
      end

      def expect_review(response = nil, process_status: success, previous_findings: nil, disagreements: [], &block)
        review_prompt = satisfy do |prompt|
          prompt.include?('Independently review the actual workspace changes') &&
            prompt.include?(JSON.generate(task)) && !prompt.include?('Implementation summary')
        end
        if previous_findings
          context = { previous_findings: previous_findings, unresolved_disagreements: disagreements }
          review_prompt = review_prompt.and(include(JSON.generate(context)))
        end
        expect_structured_response(response, prompt: review_prompt, process_status: process_status, &block)
      end

      def expect_correction(response = nil, findings:, latest_summary: summary, prior_disagreements: [], process_status: success, &block)
        context = { task: task, latest_implementation_summary: latest_summary, review_findings: findings,
                    prior_disagreements: prior_disagreements }
        expect_structured_response(response, prompt: include('Correct the implementation', JSON.generate(context)),
                                   process_status: process_status, sandbox: 'workspace-write', &block)
      end

      context 'when the route is human' do
        let(:clarification) { true }

        it 'only reports the assessment' do
          expect_assessment

          expect { expect(status).to eq(0) }.to workflow_result('human')
        end
      end

      context 'when the assessment is invalid' do
        let(:risk) { 'unknown' }

        it 'stops before running any execution session' do
          expect_assessment

          expect { expect(status).to eq(1) }.to output("Invalid assessment output: response does not match the schema.\n").to_stderr
            .and workflow_result(nil, assessed: false, failure: { stage: 'assessment', exit_code: 1 })
        end
      end

      context 'when the route is implement' do
        let(:risk) { 'low' }
        let(:arguments) { [task, '--execute'] }

        it 'runs implementation in a workspace-write session and verifies it' do
          assessment_dir = nil
          expect_assessment { |schema_path| assessment_dir = File.dirname(schema_path) }
          expect_implementation.and_invoke(lambda do |*|
            expect(File).not_to exist(assessment_dir)
            [summary, '', success]
          end)
          expect_verification.and_return(["Specs passed\n", '', success])

          expect { expect(status).to eq(0) }.to output("Specs passed\n").to_stderr
            .and workflow_result('implement', attempts: [verified_attempt])
        end
      end

      it 'stops before verification when implementation fails' do
        expect_assessment
        expect_implementation.and_return(['', 'Implementation error', failure])

        expect { expect(status).to eq(7) }.to output("Codex implementation failed (exit 7).\nImplementation error\n").to_stderr
          .and workflow_result('implement_and_review', failure: { stage: 'implementation', attempt: 1, exit_code: 7 })
      end

      it 'reports failing specs and stops before review' do
        expect_assessment
        expect_implementation.and_return([summary, '', success])
        expect_verification.and_return(["1 example, 1 failure\n", "RSpec warning\n", failure])

        expect { expect(status).to eq(7) }.to output("1 example, 1 failure\nRSpec warning\nVerification failed (exit 7).\n").to_stderr
          .and workflow_result('implement_and_review', attempts: [implementation_attempt],
                               failure: { stage: 'verification', attempt: 1, exit_code: 7 })
      end

      it 'stops before review if verification cannot start' do
        expect_assessment
        expect_implementation.and_return([summary, '', success])
        expect_verification.and_raise(Errno::ENOENT, 'bundle')

        expect { expect(status).to eq(1) }.to output(/Could not run bundle exec rspec/).to_stderr
          .and workflow_result('implement_and_review', attempts: [implementation_attempt],
                               failure: { stage: 'verification', attempt: 1, exit_code: 1 })
      end

      context 'when implementation and verification succeed on the review route' do
        before do
          expect_assessment
          expect_implementation.and_return([summary, '', success])
          expect_verification.and_return(['', '', success])
        end

        it 'reviews the workspace in a fresh read-only session and accepts an empty findings array' do
          expect_review(JSON.generate(findings: [])) do |schema_path|
            finding_schema = JSON.parse(File.read(schema_path)).dig('properties', 'findings', 'items')
            expect(finding_schema.fetch('required')).to contain_exactly('severity', 'message', 'evidence')
            expect(finding_schema.dig('properties', 'severity', 'enum')).to contain_exactly('blocking', 'non_blocking')
          end

          expect { expect(status).to eq(0) }.to workflow_result('implement_and_review',
            attempts: [verified_attempt.merge(findings: [])])
        end

        it 'reports non-blocking findings and succeeds' do
          expect_review(JSON.generate(findings: [non_blocking]))

          attempt = verified_attempt.merge(findings: [non_blocking])
          expect { expect(status).to eq(0) }.to workflow_result('implement_and_review', attempts: [attempt])
            .and output('').to_stderr
        end

        it 'stops when review fails' do
          expect_review(process_status: failure)

          expect { expect(status).to eq(7) }.to output("Codex review failed (exit 7).\n").to_stderr
            .and workflow_result('implement_and_review', attempts: [verified_attempt],
                                 failure: { stage: 'review', attempt: 1, exit_code: 7 })
        end

        [
          ['missing', nil, 'Codex review produced no final message.'],
          ['malformed', '{', 'response is not valid JSON.'],
          ['missing evidence', '{"findings":[{"severity":"blocking","message":"Missing evidence"}]}',
           'response does not match the schema.'],
          ['invalid severity', '{"findings":[{"severity":"critical","message":"Bad severity","evidence":"orders.rb:12"}]}',
           'response does not match the schema.']
        ].each do |description, response, diagnostic|
          it "rejects #{description} review output and retains completed stages" do
            expect_review(response)

            expect { expect(status).to eq(1) }.to output("Invalid review output: #{diagnostic}\n").to_stderr
              .and workflow_result('implement_and_review', attempts: [verified_attempt],
                                   failure: { stage: 'review', attempt: 1, exit_code: 1 })
          end
        end

        context 'when the initial review reports blocking findings' do
          let(:blocking) do
            { 'severity' => 'blocking', 'message' => 'Order can be lost', 'evidence' => 'orders.rb:25' }
          end
          let(:initial_findings) { [non_blocking, blocking] }
          let(:initial_attempt) { verified_attempt.merge(findings: initial_findings) }
          let(:first_correction) do
            { summary: 'The order write is transactional',
              disagreements: [{ finding: blocking.fetch('message'), reason: 'The transaction rolls back the write.' }] }
          end

          before { expect_review(JSON.generate(findings: initial_findings)) }

          it 'verifies and independently reviews a correction, then succeeds with only non-blocking findings' do
            expect_correction(JSON.generate(first_correction), findings: initial_findings) do |schema_path|
              schema = JSON.parse(File.read(schema_path))
              expect(schema.fetch('required')).to contain_exactly('summary', 'disagreements')
              expect(schema.dig('properties', 'disagreements', 'items', 'required')).to contain_exactly('finding', 'reason')
            end
            expect_verification.and_return(["Specs passed after correction\n", '', success])
            expect_review(JSON.generate(findings: [non_blocking]), previous_findings: initial_findings,
                          disagreements: first_correction.fetch(:disagreements))

            correction_attempt = first_correction.merge(verification: { exit_code: 0 }, findings: [non_blocking])
            expect { expect(status).to eq(0) }.to output("Specs passed after correction\n").to_stderr
              .and workflow_result('implement_and_review', attempts: [initial_attempt, correction_attempt])
          end

          context 'when the first follow-up review reports a new blocker' do
            let(:new_blocker) do
              { 'severity' => 'blocking', 'message' => 'Cancellation can race', 'evidence' => 'orders.rb:31' }
            end
            let(:follow_up_findings) { [blocking, new_blocker] }
            let(:first_correction_attempt) do
              first_correction.merge(verification: { exit_code: 0 }, findings: follow_up_findings)
            end

            before do
              expect_correction(JSON.generate(first_correction), findings: initial_findings)
              expect_verification.and_return(['', '', success])
              expect_review(JSON.generate(findings: follow_up_findings), previous_findings: initial_findings,
                            disagreements: first_correction.fetch(:disagreements))
            end

            [true, false].each do |clears_blockers|
              it(clears_blockers ? 'succeeds after the second correction clears the blockers' : 'fails after two corrections') do
                second_correction = { summary: 'Cancellation now takes the order lock',
                                      disagreements: clears_blockers ? [] : first_correction.fetch(:disagreements) }
                expect_correction(JSON.generate(second_correction), findings: follow_up_findings,
                                  latest_summary: first_correction.fetch(:summary),
                                  prior_disagreements: first_correction.fetch(:disagreements))
                expect_verification.and_return(['', '', success])
                final_findings = clears_blockers ? [] : [blocking]
                expect_review(JSON.generate(findings: final_findings), previous_findings: follow_up_findings,
                              disagreements: second_correction.fetch(:disagreements))

                second_correction_attempt = second_correction.merge(verification: { exit_code: 0 }, findings: final_findings)
                attempts = [initial_attempt, first_correction_attempt, second_correction_attempt]
                exit_code = clears_blockers ? 0 : 1
                diagnostic = clears_blockers ? '' : "Review reported blocking findings.\n"
                failure_result = { stage: 'review', attempt: 3, exit_code: 1 } unless clears_blockers
                expect { expect(status).to eq(exit_code) }.to output(diagnostic).to_stderr
                  .and workflow_result('implement_and_review', attempts: attempts, failure: failure_result)
              end
            end

            it 'stops on a correction process failure and retains the prior attempts' do
              expect_correction(findings: follow_up_findings, latest_summary: first_correction.fetch(:summary),
                                prior_disagreements: first_correction.fetch(:disagreements), process_status: failure)

              expect { expect(status).to eq(7) }.to output("Codex correction failed (exit 7).\n").to_stderr
                .and workflow_result('implement_and_review', attempts: [initial_attempt, first_correction_attempt],
                                     failure: { stage: 'correction', attempt: 3, exit_code: 7 })
            end
          end

          it 'stops on an invalid correction response before verifying again' do
            invalid_response = { summary: 'No changes', disagreements: [{ finding: 'Order can be lost' }] }
            expect_correction(JSON.generate(invalid_response), findings: initial_findings)

            expect { expect(status).to eq(1) }.to output("Invalid correction output: response does not match the schema.\n").to_stderr
              .and workflow_result('implement_and_review', attempts: [initial_attempt],
                                   failure: { stage: 'correction', attempt: 2, exit_code: 1 })
          end

          it 'stops on a correction process failure even when another attempt is available' do
            expect_correction(findings: initial_findings, process_status: failure)

            expect { expect(status).to eq(7) }.to output("Codex correction failed (exit 7).\n").to_stderr
              .and workflow_result('implement_and_review', attempts: [initial_attempt],
                                   failure: { stage: 'correction', attempt: 2, exit_code: 7 })
          end

          it 'stops when verification fails after a correction' do
            expect_correction(JSON.generate(first_correction), findings: initial_findings)
            expect_verification.and_return(["Specs failed\n", '', failure])

            expect { expect(status).to eq(7) }.to output("Specs failed\nVerification failed (exit 7).\n").to_stderr
              .and workflow_result('implement_and_review', attempts: [initial_attempt, first_correction],
                                   failure: { stage: 'verification', attempt: 2, exit_code: 7 })
          end

          it 'stops when a follow-up review response is invalid' do
            expect_correction(JSON.generate(first_correction), findings: initial_findings)
            expect_verification.and_return(['', '', success])
            expect_review('{', previous_findings: initial_findings, disagreements: first_correction.fetch(:disagreements))

            correction_attempt = first_correction.merge(verification: { exit_code: 0 })
            expect { expect(status).to eq(1) }.to output("Invalid review output: response is not valid JSON.\n").to_stderr
              .and workflow_result('implement_and_review', attempts: [initial_attempt, correction_attempt],
                                   failure: { stage: 'review', attempt: 2, exit_code: 1 })
          end
        end
      end
    end
  end
end
