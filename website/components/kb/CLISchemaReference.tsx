import schema from "@/lib/kb/cli-schema.json";

// CLI reference 渲染器: 数据来自提交的 schema 快照 (单一信源是 Mos 的
// CLIOptionRegistry; MosTests/CLIKnowledgeSyncTests 守卫快照新鲜度).
// help 文案保持英文 (registry 是英文单一信源), 表格框架文案随 locale.

interface SchemaSetting {
  keyPath: string;
  kind: string;
  scope: string;
  nullable: boolean;
  default: unknown;
  help: string;
  range?: { min: number; max: number };
}

interface SchemaCommand {
  name: string;
  usage: string;
  summary: string;
}

const settings = schema.settings as SchemaSetting[];
const commands = schema.commands as SchemaCommand[];

const LABELS = {
  en: {
    commands: "Commands",
    command: "Command",
    usage: "Usage",
    summary: "Summary",
    settings: "Settings",
    key: "Key",
    type: "Type",
    scope: "Scope",
    range: "Range",
    defaultValue: "Default",
    description: "Description",
    protocol: "CLI protocol version",
  },
  zh: {
    commands: "命令",
    command: "命令",
    usage: "用法",
    summary: "说明",
    settings: "设置项",
    key: "键",
    type: "类型",
    scope: "作用域",
    range: "范围",
    defaultValue: "默认值",
    description: "描述",
    protocol: "CLI 协议版本",
  },
} as const;

function renderValue(value: unknown): string {
  if (value === null || value === undefined) return "null";
  if (typeof value === "object") return JSON.stringify(value);
  return String(value);
}

export default function CLISchemaReference({ locale }: { locale: "en" | "zh" }) {
  const t = LABELS[locale];
  return (
    // data-kb-static: 生成内容, 开发期编辑器整树跳过
    <div className="space-y-8" data-kb-static="">
      <p className="text-sm text-white/52">
        {t.protocol}: {String(schema.protocolVersion)}
      </p>

      <h2 id="commands">{t.commands}</h2>
      <div className="overflow-x-auto">
        <table>
          <thead>
            <tr>
              <th>{t.command}</th>
              <th>{t.usage}</th>
              <th>{t.summary}</th>
            </tr>
          </thead>
          <tbody>
            {commands.map((command) => (
              <tr key={command.name}>
                <td><code>{command.name}</code></td>
                <td><code>{command.usage}</code></td>
                <td>{command.summary}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>

      <h2 id="settings">{t.settings}</h2>
      <div className="overflow-x-auto">
        <table>
          <thead>
            <tr>
              <th>{t.key}</th>
              <th>{t.type}</th>
              <th>{t.scope}</th>
              <th>{t.range}</th>
              <th>{t.defaultValue}</th>
              <th>{t.description}</th>
            </tr>
          </thead>
          <tbody>
            {settings.map((setting) => (
              <tr key={`${setting.scope}-${setting.keyPath}`}>
                <td><code>{setting.keyPath}</code></td>
                <td>
                  <code>
                    {setting.kind}
                    {setting.nullable ? "?" : ""}
                  </code>
                </td>
                <td>{setting.scope}</td>
                <td>{setting.range ? `${setting.range.min}–${setting.range.max}` : "—"}</td>
                <td><code>{renderValue(setting.default)}</code></td>
                <td>{setting.help}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
    </div>
  );
}
