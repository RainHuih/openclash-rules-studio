require_relative "runtime"
require_relative "version"
require_relative "file_editor"
require_relative "draft_store"
require_relative "redactor"
require_relative "validator"
require_relative "provider_tester"
require_relative "rule_tester"
require_relative "diff_builder"
require_relative "candidate_builder"
require_relative "apply_manager"
require_relative "backup_history"
require_relative "draft_transfer"
require_relative "provider_health"
require_relative "provider_search"
require_relative "rule_stats"
require_relative "self_updater"
require_relative "shadow_rules"
require_relative "application"

module OpenclashRulesStudio
  module_function

  def dispatch(command, payload)
    application = Application.new
    data = case command
           when "ping"
             {"pong" => true, "echo" => payload}
           when "state" then application.state
           when "about" then application.about
           when "check-update" then application.check_update
           when "self-update" then application.self_update
           when "save-draft" then application.save_draft(payload)
           when "discard-draft" then application.discard_draft(payload)
           when "validate" then application.validate(payload)
           when "preview" then application.preview(payload)
           when "library" then application.library(payload)
           when "test-provider" then application.test_provider(payload)
           when "test-rule" then application.test_rule(payload)
           when "apply" then application.apply_async(payload)
           when "apply-status" then application.apply_status(payload)
           when "rule-stats" then application.rule_stats(payload)
           when "provider-health" then application.provider_health(payload)
           when "provider-refresh" then application.provider_refresh(payload)
           when "provider-search" then application.provider_search(payload)
           when "backups" then application.backups(payload)
           when "backup-diff" then application.backup_diff(payload)
           when "backup-restore" then application.backup_restore(payload)
           when "draft-export" then application.draft_export(payload)
           when "draft-import" then application.draft_import(payload)
           else
             return {
               "ok" => false,
               "error" => {
                 "code" => "unknown_command",
                 "message" => "unsupported command"
               }
             }
           end
    {"ok" => true, "data" => data}
  rescue FileEditor::InvalidSection => error
    {
      "ok" => false,
      "error" => {
        "code" => "invalid_section",
        "message" => Redactor.text(error.message)
      }
    }
  rescue Conflict => error
    {
      "ok" => false,
      "error" => {
        "code" => error.code,
        "message" => Redactor.text(error.message)
      }
    }
  rescue StandardError => error
    {
      "ok" => false,
      "error" => {
        "code" => "core_failed",
        "message" => Redactor.text(error.class.name || "AnonymousError")
      }
    }
  rescue SystemStackError, NoMemoryError => error
    # Not StandardErrors: deep nesting / runaway expansion used to
    # kill the core with no JSON output at all. Report them through
    # the same structured error channel. Interrupt/SystemExit and
    # other fatal exceptions are deliberately not caught.
    {
      "ok" => false,
      "error" => {
        "code" => "core_failed",
        "message" => Redactor.text(error.class.name || "AnonymousError")
      }
    }
  end
end
