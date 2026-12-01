require "spec_helper"

describe Wrapbox::Runner::Ecs do
  let(:task_arn) { "arn:aws:ecs:ap-northeast-1:1234:task/default/3f83f7c37e41d1862874a84a6eefd7c7" }
  let(:ecs_client) { Aws::ECS::Client.new(stub_responses: true) }
  let(:runner) do
    described_class.new(
      cluster: "default",
      region: "ap-northeast-1",
      task_definition: { task_definition_name: "task_def:1", main_container_name: "main" },
    )
  end
  # nil means that the essential parameter is omitted in the task definition
  let(:main_container_essential) { nil }

  def described_task(last_status:, exit_code: nil, stop_code: nil, stopped_reason: nil)
    {
      task_arn: task_arn,
      last_status: last_status,
      stop_code: stop_code,
      stopped_reason: stopped_reason,
      containers: [
        { name: "main", exit_code: exit_code },
        { name: "sidecar", exit_code: nil },
      ],
    }
  end

  before do
    stub_const("#{described_class}::WAIT_DELAY", 0.01)
    allow(Aws::ECS::Client).to receive(:new).and_return(ecs_client)
    allow(Wrapbox.logger).to receive(:info)
    ecs_client.stub_responses(:describe_task_definition, {
      task_definition: {
        task_definition_arn: "arn:aws:ecs:ap-northeast-1:1234:task-definition/task_def:1",
        container_definitions: [
          { name: "main", essential: main_container_essential },
          { name: "sidecar", essential: true },
        ],
      },
    })
    ecs_client.stub_responses(:run_task, { tasks: [{ task_arn: task_arn }], failures: [] })
    ecs_client.stub_responses(:describe_tasks, responses.map { |task| { tasks: [task], failures: [] } })
  end

  describe "#run_cmd" do
    context "when the main container exits with 0 before the task stops" do
      let(:responses) do
        [
          described_task(last_status: "RUNNING"),
          described_task(last_status: "DEPROVISIONING", exit_code: 0, stop_code: "EssentialContainerExited"),
          described_task(last_status: "STOPPED", exit_code: 0, stop_code: "EssentialContainerExited"),
        ]
      end

      it "returns without waiting for STOPPED when wait_task_stopped is false" do
        expect(runner.run_cmd(["echo"], wait_task_stopped: false)).to eq true
        expect(Wrapbox.logger).to have_received(:info).with(/Main Container Exited: #{task_arn}/)
        expect(Wrapbox.logger).not_to have_received(:info).with(/Stop Task/)
      end

      it "waits for STOPPED by default" do
        expect(runner.run_cmd(["echo"])).to eq true
        expect(Wrapbox.logger).to have_received(:info).with(/Stop Task: #{task_arn}/)
        expect(Wrapbox.logger).not_to have_received(:info).with(/Main Container Exited/)
      end
    end

    context "when the main container exits with 0 before the task gets a stop code" do
      let(:responses) do
        [
          described_task(last_status: "RUNNING"),
          described_task(last_status: "RUNNING", exit_code: 0),
          described_task(last_status: "STOPPED", exit_code: 0, stop_code: "EssentialContainerExited"),
        ]
      end

      [nil, true].each do |essential|
        context "and the main container's essential parameter is #{essential.inspect}" do
          let(:main_container_essential) { essential }

          it "returns without waiting for STOPPED" do
            expect(runner.run_cmd(["echo"], wait_task_stopped: false)).to eq true
            expect(Wrapbox.logger).to have_received(:info).with(/Main Container Exited: #{task_arn}/)
            expect(Wrapbox.logger).not_to have_received(:info).with(/Stop Task/)
          end
        end
      end

      context "and the main container is not essential" do
        let(:main_container_essential) { false }

        it "waits for STOPPED" do
          expect(runner.run_cmd(["echo"], wait_task_stopped: false)).to eq true
          expect(Wrapbox.logger).to have_received(:info).with(/Stop Task: #{task_arn}/)
          expect(Wrapbox.logger).not_to have_received(:info).with(/Main Container Exited/)
        end
      end
    end

    context "when the task keeps running after the non-essential main container exits with 0" do
      let(:main_container_essential) { false }
      let(:responses) do
        [
          described_task(last_status: "RUNNING"),
          described_task(last_status: "RUNNING", exit_code: 0),
        ]
      end

      it "stops the task at the timeout" do
        allow(ecs_client).to receive(:stop_task).and_call_original
        expect { runner.run_cmd(["echo"], wait_task_stopped: false, timeout: 0.5) }.to raise_error(described_class::ExecutionTimeout)
        expect(ecs_client).to have_received(:stop_task).with(hash_including(task: task_arn, reason: "process timeout"))
      end
    end

    context "when EC2 instances are launched for the tasks" do
      let(:runner) do
        described_class.new(
          cluster: "default",
          region: "ap-northeast-1",
          task_definition: { task_definition_name: "task_def:1", main_container_name: "main" },
          launch_instances: { launch_template: { launch_template_name: "template" } },
        )
      end
      let(:instance_manager) do
        instance_double(
          Wrapbox::Runner::Ecs::InstanceManager,
          start_preparing_instances: nil,
          pop_ec2_instance_id: "i-0123456789abcdef0",
          terminate_instance: nil,
          terminate_all_instances: nil,
        )
      end
      let(:responses) do
        [
          described_task(last_status: "RUNNING"),
          described_task(last_status: "DEPROVISIONING", exit_code: 0, stop_code: "EssentialContainerExited"),
          described_task(last_status: "STOPPED", exit_code: 0, stop_code: "EssentialContainerExited"),
        ]
      end

      before do
        allow(Wrapbox::Runner::Ecs::InstanceManager).to receive(:new).and_return(instance_manager)
      end

      it "waits for STOPPED before terminating the instance even when wait_task_stopped is false" do
        expect(runner.run_cmd(["echo"], wait_task_stopped: false)).to eq true
        expect(Wrapbox.logger).to have_received(:info).with(/Stop Task: #{task_arn}/)
        expect(instance_manager).to have_received(:terminate_instance).with("i-0123456789abcdef0")
        expect(Wrapbox.logger).not_to have_received(:info).with(/Main Container Exited/)
      end
    end

    context "when the main container exits with non-zero" do
      let(:responses) do
        [
          described_task(last_status: "RUNNING"),
          described_task(last_status: "DEPROVISIONING", exit_code: 1, stop_code: "EssentialContainerExited"),
          described_task(last_status: "STOPPED", exit_code: 1, stop_code: "EssentialContainerExited"),
        ]
      end

      it "waits for STOPPED and raises ExecutionFailure" do
        expect { runner.run_cmd(["echo"], wait_task_stopped: false) }.to raise_error(described_class::ExecutionFailure)
        expect(Wrapbox.logger).to have_received(:info).with(/Stop Task: #{task_arn}/)
      end
    end

    context "when the task is interrupted although the main container exits with 0" do
      let(:responses) do
        [
          described_task(last_status: "RUNNING"),
          described_task(last_status: "DEPROVISIONING", exit_code: 0, stop_code: "SpotInterruption"),
          described_task(last_status: "STOPPED", exit_code: 0, stop_code: "SpotInterruption", stopped_reason: "Task stopped"),
        ]
      end

      it "waits for STOPPED" do
        expect(runner.run_cmd(["echo"], wait_task_stopped: false)).to eq true
        expect(Wrapbox.logger).to have_received(:info).with(/Stop Task: #{task_arn}/)
        expect(Wrapbox.logger).not_to have_received(:info).with(/Main Container Exited/)
      end
    end
  end
end
