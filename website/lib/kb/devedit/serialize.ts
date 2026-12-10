// 提交时的微型序列化器: 把 contentEditable 的 DOM 转回 Markdown 风味文本.
// 覆盖 strong/em/u/del/code/a 六类内联记号; 其余节点降级取 textContent.
// (u 无 Markdown 对应记号, 以 MDX 允许的内联 <u> 标签保留.)
// 块内禁换行: 全部空白归一为单个空格.

function serializeNode(node: Node): string {
  if (node.nodeType === Node.TEXT_NODE) {
    return node.textContent ?? "";
  }
  if (node.nodeType !== Node.ELEMENT_NODE) return "";
  const element = node as HTMLElement;
  const inner = Array.from(element.childNodes).map(serializeNode).join("");
  switch (element.tagName) {
    case "STRONG":
    case "B":
      return `**${inner}**`;
    case "EM":
    case "I":
      return `*${inner}*`;
    case "U":
      return `<u>${inner}</u>`;
    case "DEL":
    case "S":
    case "STRIKE":
      return `~~${inner}~~`;
    case "CODE":
      return `\`${element.textContent ?? ""}\``;
    case "A": {
      const href = element.getAttribute("href") ?? "";
      return href ? `[${inner}](${href})` : inner;
    }
    case "BR":
      return " ";
    default:
      return inner;
  }
}

/** DOM → Markdown 风味单行文本 */
export function serializeMarkdown(root: HTMLElement): string {
  return serializeNode(root).replace(/\s+/g, " ").trim();
}

/** DOM → 纯文本单行 (定位锚用) */
export function plainText(root: HTMLElement): string {
  return (root.textContent ?? "").replace(/\s+/g, " ").trim();
}
