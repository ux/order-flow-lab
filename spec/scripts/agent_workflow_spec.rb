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
    let(:change_needed) { true }
    let(:assessment) do
      {
        scope: 'local', risk: risk, requires_clarification: clarification, reason: 'Test assessment',
        requirements: ['Preserve the order workflow'], proposed_approach: 'Update the order operation', change_needed: change_needed
      }
    end
    let(:success) { instance_double(Process::Status, success?: true) }
    let(:failure) { instance_double(Process::Status, success?: false, exitstatus: 7, to_s: 'exit 7') }

    def workflow_result(route, attempts: [], failure: nil, assessed: true, outcome: nil)
      expected = { assessment: assessed ? assessment : nil, route: route, attempts: attempts }
      expected[:failure] = failure if failure
      expected[:outcome] = outcome if outcome
      output(satisfy { |json| JSON.parse(json) == JSON.parse(JSON.generate(expected)) }).to_stdout
    end

    def expect_codex(sandbox, *options, prompt:, &implementation)
      expect(Open3).to receive(:capture3).with(
        'codex', '--ask-for-approval', 'never', 'exec', '--sandbox', sandbox,
        '--no-subagents', '--disable', 'multi_agent_v2', '--cd', File.expand_path('../..', __dir__),
        *options, '-', stdin_data: prompt, &implementation
      ).ordered
    end

    def expect_structured_response(response, prompt:, process_status: success, sandbox: 'read-only', stderr: '')
      expect_codex(sandbox, '--output-schema', kind_of(String), '--output-last-message', kind_of(String),
                   prompt: prompt) do |*args|
        schema_path, _, output_path = args.drop(args.index('--output-schema') + 1)
        yield schema_path if block_given?
        File.write(output_path, response) if response
        ['Codex transcript', stderr, process_status]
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
      let(:implementation) { { outcome: 'changed', summary: summary, disagreements: [], reassessment: nil } }
      let(:implementation_attempt) { { modification: implementation } }
      let(:verified_attempt) { implementation_attempt.merge(verification: { exit_code: 0 }) }
      let(:non_blocking) do
        { 'severity' => 'non_blocking', 'message' => 'Clarify the name', 'evidence' => 'orders.rb:12' }
      end

      def expect_implementation(response = implementation, process_status: success, stderr: '', route: 'implement_and_review', &block)
        context = { task: task, assessment: assessment, route: route }
        expect_structured_response(JSON.generate(response), prompt: include(JSON.generate(context)), sandbox: 'workspace-write',
                                   process_status: process_status, stderr: stderr, &block)
      end

      def review_result(findings, reassessment: nil)
        { findings: findings, reason: 'Checked the order operation against the task.', reassessment: reassessment }
      end

      def expect_verification
        expect(Open3).to receive(:capture3).with('bundle', 'exec', 'rspec', chdir: File.expand_path('../..', __dir__)).ordered
      end

      def expect_review(response = nil, process_status: success, previous_findings: nil, disagreements: [], no_change_reason: nil,
                        modification_ran: true, reassessment_evidence: [], &block)
        context = { task: task, assessment: assessment, route: 'implement_and_review' }
        context[:reassessment_evidence] = reassessment_evidence unless reassessment_evidence.empty?
        context[:previous_findings] = previous_findings if previous_findings
        context[:unresolved_disagreements] = disagreements if modification_ran
        context[:no_change_reason] = no_change_reason if no_change_reason
        prompt = include('Independently review the current workspace', JSON.generate(context))
        response = JSON.generate(review_result(response)) if response.is_a?(Array)
        expect_structured_response(response, prompt: prompt, process_status: process_status, &block)
      end

      def expect_correction(response = nil, findings:, latest_summary: summary, prior_disagreements: [], process_status: success,
                            reassessment_evidence: [], &block)
        context = { task: task, assessment: assessment, route: 'implement_and_review' }
        context[:reassessment_evidence] = reassessment_evidence unless reassessment_evidence.empty?
        context[:review_findings] = findings
        if latest_summary
          context[:latest_implementation_summary] = latest_summary
          context[:prior_disagreements] = prior_disagreements
        end
        expect_structured_response(response, prompt: include(JSON.generate(context)),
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
          expect_implementation(route: 'implement') { expect(File).not_to exist(assessment_dir) }
          expect_verification.and_return(["Specs passed\n", '', success])

          expect { expect(status).to eq(0) }.to output("Specs passed\n").to_stderr
            .and workflow_result('implement', attempts: [verified_attempt], outcome: 'changed')
        end

        it 'verifies an unchanged implementation without adding independent review' do
          unchanged = implementation.merge(outcome: 'unchanged', summary: 'The existing order operation already preserves the workflow.')
          expect_assessment
          expect_implementation(unchanged, route: 'implement')
          expect_verification.and_return(['', '', success])

          attempt = { modification: unchanged, verification: { exit_code: 0 } }
          expect { expect(status).to eq(0) }.to workflow_result('implement', attempts: [attempt], outcome: 'unchanged')
        end

        it 'adds independent review when material new evidence increases the risk of an unchanged result' do
          reassessment = { scope: 'cross_component', risk: 'medium', requires_clarification: false,
                           reason: 'The same order guarantee also applies to replays through the API.' }
          unchanged = implementation.merge(outcome: 'unchanged', summary: 'The API and operation already preserve the workflow.',
                                           reassessment: reassessment)
          expect_assessment
          expect_implementation(unchanged, route: 'implement')
          expect_verification.and_return(['', '', success])
          expect_review([], no_change_reason: unchanged.fetch(:summary),
                        reassessment_evidence: [{ attempt: 1, stage: 'modification', reason: reassessment.fetch(:reason) }])

          attempt = { modification: unchanged, verification: { exit_code: 0 }, review: review_result([]) }
          expect { expect(status).to eq(0) }.to workflow_result('implement_and_review', attempts: [attempt], outcome: 'unchanged')
        end

        it 'carries modifier and reviewer evidence through correction and re-review in order' do
          modifier_reassessment = { scope: 'cross_component', risk: 'medium', requires_clarification: false,
                                    reason: 'The batch importer calls the same order operation as the API.' }
          reviewer_reassessment = { scope: 'cross_component', risk: 'high', requires_clarification: false,
                                    reason: 'The retry worker can also replay orders after a timeout.' }
          modified = implementation.merge(reassessment: modifier_reassessment)
          finding = { severity: 'blocking', message: 'Concurrent imports can create duplicate orders', evidence: 'orders.rb:25' }
          first_review = review_result([finding], reassessment: reviewer_reassessment)
          modifier_evidence = { attempt: 1, stage: 'modification', reason: modifier_reassessment.fetch(:reason) }
          reviewer_evidence = { attempt: 1, stage: 'review', reason: reviewer_reassessment.fetch(:reason) }
          history = [modifier_evidence, reviewer_evidence]
          correction = implementation.merge(summary: 'The importer now uses the shared order lock.')

          expect_assessment
          expect_implementation(modified, route: 'implement')
          expect_verification.and_return(['', '', success])
          expect_review(JSON.generate(first_review), reassessment_evidence: [modifier_evidence])
          expect_correction(JSON.generate(correction), findings: [finding], reassessment_evidence: history)
          expect_verification.and_return(['', '', success])
          expect_review([], previous_findings: [finding], reassessment_evidence: history)

          attempts = [verified_attempt.merge(modification: modified, review: first_review),
                      verified_attempt.merge(modification: correction, review: review_result([]))]
          expect { expect(status).to eq(0) }.to workflow_result('implement_and_review', attempts: attempts, outcome: 'changed')
        end
      end

      context 'when assessment finds that the requirements are already met' do
        let(:change_needed) { false }
        let(:verification) { { verification: { exit_code: 0 } } }

        before do
          expect_assessment
          expect_verification.and_return(['', '', success])
        end

        context 'with low risk' do
          let(:risk) { 'low' }

          it 'verifies without recording a modification or review' do
            expect { expect(status).to eq(0) }.to workflow_result('implement', attempts: [verification], outcome: 'unchanged')
          end
        end

        it 'keeps independent review for medium risk without recording a modification' do
          expect_review([], modification_ran: false)

          expect { expect(status).to eq(0) }.to workflow_result('implement_and_review',
            attempts: [verification.merge(review: review_result([]))], outcome: 'unchanged')
        end

        it 'allows a correction when independent review finds an unmet requirement' do
          finding = { severity: 'blocking', message: 'Replay misses the required guarantee', evidence: 'orders.rb:25' }
          expect_review([finding], modification_ran: false)
          expect_correction(JSON.generate(implementation), findings: [finding], latest_summary: nil)
          expect_verification.and_return(['', '', success])
          expect_review([], previous_findings: [finding])

          attempts = [verification.merge(review: review_result([finding])), verified_attempt.merge(review: review_result([]))]
          expect { expect(status).to eq(0) }.to workflow_result('implement_and_review', attempts: attempts, outcome: 'changed')
        end
      end

      it 'retains an executed modification that reports a user decision is required' do
        reassessment = { scope: 'local', risk: 'medium', requires_clarification: true,
                         reason: 'The task explicitly requires a database constraint that conflicts with retained orders.' }
        unchanged = implementation.merge(outcome: 'unchanged', reassessment: reassessment)
        expect_assessment
        expect_implementation(unchanged)

        expect { expect(status).to eq(1) }.to output("Human decision required: #{reassessment.fetch(:reason)}\n").to_stderr
          .and workflow_result('human', attempts: [{ modification: unchanged }],
                               failure: { stage: 'implementation', attempt: 1, exit_code: 1 })
      end

      it 'rejects a reassessment without evidence' do
        reassessment = { scope: 'local', risk: 'high', requires_clarification: false, reason: ' ' }
        expect_assessment
        expect_implementation(implementation.merge(reassessment: reassessment))

        expect { expect(status).to eq(1) }.to output("Invalid implementation output: response does not match the schema.\n").to_stderr
          .and workflow_result('implement_and_review', failure: { stage: 'implementation', attempt: 1, exit_code: 1 })
      end

      it 'stops before verification when implementation fails' do
        expect_assessment
        expect_implementation(nil, process_status: failure, stderr: 'Implementation error')

        expect { expect(status).to eq(7) }.to output("Codex implementation failed (exit 7).\nImplementation error\n").to_stderr
          .and workflow_result('implement_and_review', failure: { stage: 'implementation', attempt: 1, exit_code: 7 })
      end

      it 'reports failing specs and stops before review' do
        expect_assessment
        expect_implementation
        expect_verification.and_return(["1 example, 1 failure\n", "RSpec warning\n", failure])

        expect { expect(status).to eq(7) }.to output("1 example, 1 failure\nRSpec warning\nVerification failed (exit 7).\n").to_stderr
          .and workflow_result('implement_and_review', attempts: [implementation_attempt],
                               failure: { stage: 'verification', attempt: 1, exit_code: 7 })
      end

      it 'stops before review if verification cannot start' do
        expect_assessment
        expect_implementation
        expect_verification.and_raise(Errno::ENOENT, 'bundle')

        expect { expect(status).to eq(1) }.to output(/Could not run bundle exec rspec/).to_stderr
          .and workflow_result('implement_and_review', attempts: [implementation_attempt],
                               failure: { stage: 'verification', attempt: 1, exit_code: 1 })
      end

      context 'when implementation and verification succeed on the review route' do
        before do
          expect_assessment
          expect_implementation
          expect_verification.and_return(['', '', success])
        end

        it 'reviews the workspace in a fresh read-only session and accepts an empty findings array' do
          expect_review([]) do |schema_path|
            finding_schema = JSON.parse(File.read(schema_path)).dig('properties', 'findings', 'items')
            expect(finding_schema.fetch('required')).to contain_exactly('severity', 'message', 'evidence')
            expect(finding_schema.dig('properties', 'severity', 'enum')).to contain_exactly('blocking', 'non_blocking')
          end

          expect { expect(status).to eq(0) }.to workflow_result('implement_and_review',
            attempts: [verified_attempt.merge(review: review_result([]))], outcome: 'changed')
        end

        it 'reports non-blocking findings and succeeds' do
          expect_review([non_blocking])

          attempt = verified_attempt.merge(review: review_result([non_blocking]))
          expect { expect(status).to eq(0) }.to workflow_result('implement_and_review', attempts: [attempt], outcome: 'changed')
            .and output('').to_stderr
        end

        it 'stops when review fails' do
          expect_review(process_status: failure)

          expect { expect(status).to eq(7) }.to output("Codex review failed (exit 7).\n").to_stderr
            .and workflow_result('implement_and_review', attempts: [verified_attempt],
                                 failure: { stage: 'review', attempt: 1, exit_code: 7 })
        end

        it 'surfaces a requirement dispute that needs a user decision before attempting corrections' do
          reassessment = { scope: 'local', risk: 'medium', requires_clarification: true,
                           reason: 'Confirm whether the explicitly requested ordering guarantee applies to legacy orders.' }
          review = review_result([non_blocking], reassessment: reassessment)
          expect_review(JSON.generate(review))

          expect { expect(status).to eq(1) }.to output("Human decision required: #{reassessment.fetch(:reason)}\n").to_stderr
            .and workflow_result('human', attempts: [verified_attempt.merge(review: review)],
                                 failure: { stage: 'review', attempt: 1, exit_code: 1 })
        end

        [
          ['missing', nil, 'Codex review produced no final message.'],
          ['malformed', '{', 'response is not valid JSON.'],
          ['missing evidence', JSON.generate(findings: [{ severity: 'blocking', message: 'Missing evidence' }], reason: 'Checked.', reassessment: nil),
           'response does not match the schema.'],
          ['invalid severity', JSON.generate(findings: [{ severity: 'critical', message: 'Bad severity', evidence: 'orders.rb:12' }], reason: 'Checked.', reassessment: nil),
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
          let(:initial_attempt) { verified_attempt.merge(review: review_result(initial_findings)) }
          let(:first_correction) do
            { outcome: 'unchanged', summary: 'The order write is transactional', reassessment: nil,
              disagreements: [{ finding: blocking.fetch('message'), reason: 'The transaction rolls back the write.' }] }
          end

          before { expect_review(initial_findings) }

          it 'keeps the overall changed outcome when review accepts an unchanged correction' do
            expect_correction(JSON.generate(first_correction), findings: initial_findings) do |schema_path|
              schema = JSON.parse(File.read(schema_path))
              expect(schema.fetch('required')).to contain_exactly('outcome', 'summary', 'disagreements', 'reassessment')
              expect(schema.dig('properties', 'disagreements', 'items', 'required')).to contain_exactly('finding', 'reason')
            end
            expect_verification.and_return(["Specs passed after correction\n", '', success])
            expect_review([non_blocking], previous_findings: initial_findings,
                          disagreements: first_correction.fetch(:disagreements), no_change_reason: first_correction.fetch(:summary))

            correction_attempt = { modification: first_correction, verification: { exit_code: 0 }, review: review_result([non_blocking]) }
            expect { expect(status).to eq(0) }.to output("Specs passed after correction\n").to_stderr
              .and workflow_result('implement_and_review', attempts: [initial_attempt, correction_attempt], outcome: 'changed')
          end

          context 'when the first follow-up review reports a new blocker' do
            let(:new_blocker) do
              { 'severity' => 'blocking', 'message' => 'Cancellation can race', 'evidence' => 'orders.rb:31' }
            end
            let(:follow_up_findings) { [blocking, new_blocker] }
            let(:first_correction_attempt) do
              { modification: first_correction, verification: { exit_code: 0 }, review: review_result(follow_up_findings) }
            end

            before do
              expect_correction(JSON.generate(first_correction), findings: initial_findings)
              expect_verification.and_return(['', '', success])
              expect_review(follow_up_findings, previous_findings: initial_findings,
                            disagreements: first_correction.fetch(:disagreements), no_change_reason: first_correction.fetch(:summary))
            end

            [true, false].each do |clears_blockers|
              it(clears_blockers ? 'succeeds after the second correction clears the blockers' : 'fails after two corrections') do
                second_correction = { outcome: 'changed', summary: 'Cancellation now takes the order lock', reassessment: nil,
                                      disagreements: clears_blockers ? [] : first_correction.fetch(:disagreements) }
                expect_correction(JSON.generate(second_correction), findings: follow_up_findings,
                                  latest_summary: first_correction.fetch(:summary),
                                  prior_disagreements: first_correction.fetch(:disagreements))
                expect_verification.and_return(['', '', success])
                final_findings = clears_blockers ? [] : [blocking]
                expect_review(final_findings, previous_findings: follow_up_findings,
                              disagreements: second_correction.fetch(:disagreements))

                second_correction_attempt = { modification: second_correction, verification: { exit_code: 0 }, review: review_result(final_findings) }
                attempts = [initial_attempt, first_correction_attempt, second_correction_attempt]
                exit_code = clears_blockers ? 0 : 1
                diagnostic = clears_blockers ? '' : "Review reported blocking findings.\n"
                failure_result = { stage: 'review', attempt: 3, exit_code: 1 } unless clears_blockers
                expect { expect(status).to eq(exit_code) }.to output(diagnostic).to_stderr
                  .and workflow_result('implement_and_review', attempts: attempts, failure: failure_result, outcome: clears_blockers ? 'changed' : nil)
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
            invalid_response = { outcome: 'unchanged', summary: 'No changes', disagreements: [{ finding: 'Order can be lost' }], reassessment: nil }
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
              .and workflow_result('implement_and_review', attempts: [initial_attempt, { modification: first_correction }],
                                   failure: { stage: 'verification', attempt: 2, exit_code: 7 })
          end

          it 'stops when a follow-up review response is invalid' do
            expect_correction(JSON.generate(first_correction), findings: initial_findings)
            expect_verification.and_return(['', '', success])
            expect_review('{', previous_findings: initial_findings, disagreements: first_correction.fetch(:disagreements), no_change_reason: first_correction.fetch(:summary))

            correction_attempt = { modification: first_correction, verification: { exit_code: 0 } }
            expect { expect(status).to eq(1) }.to output("Invalid review output: response is not valid JSON.\n").to_stderr
              .and workflow_result('implement_and_review', attempts: [initial_attempt, correction_attempt],
                                   failure: { stage: 'review', attempt: 2, exit_code: 1 })
          end
        end
      end
    end
  end
end
