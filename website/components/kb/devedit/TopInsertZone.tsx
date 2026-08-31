"use client";

import { useState } from "react";
import { InsertStrip } from "./EditableBlock";
import InsertEditor, { PendingInserts } from "./InsertEditor";
import { useDevEdit } from "./DevEditProvider";
import { useDevEditPage } from "./DevEditPage";

// 文首插入区: afterLine = 0, 以正文首块文本为 next 锚.
// 热区挂在零高度定位壳上, 覆盖首块上缘间距, 不占文档流.
export default function TopInsertZone() {
  const { editing } = useDevEdit();
  const page = useDevEditPage();
  const [open, setOpen] = useState(false);
  if (!editing || !page) return null;
  return (
    <>
      <PendingInserts as="p" file={page.file} afterLine={0} />
      {open ? (
        <InsertEditor
          as="p"
          page={page}
          afterLine={0}
          anchorBefore=""
          context={{ prevText: "", nextText: "" }}
          onClose={() => setOpen(false)}
        />
      ) : (
        <div className="relative h-0">
          <InsertStrip offsetClass="top-0" onOpen={() => setOpen(true)} />
        </div>
      )}
    </>
  );
}
