import { getReleaseNotes } from "@/lib/kb/release-notes";

// 版本记录列表 (server 组件, 构建时物化)
export default function ReleaseNotesList({ locale }: { locale: "en" | "zh" }) {
  const notes = getReleaseNotes(locale);
  if (notes.length === 0) {
    return <p>{locale === "zh" ? "暂无版本记录。" : "No release notes yet."}</p>;
  }
  return (
    <ul>
      {notes.map((note) => (
        <li key={note.version}>
          <a href={note.href}>{note.version}</a>
        </li>
      ))}
    </ul>
  );
}
