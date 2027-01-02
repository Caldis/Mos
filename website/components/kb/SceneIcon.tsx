import Image from "next/image";
import dock from "@/assets/image/scroll-scenes/dock.png";
import mirroring from "@/assets/image/scroll-scenes/iphone-mirroring.png";
import ishot from "@/assets/image/scroll-scenes/ishot.png";

const icons = { dock, mirroring, ishot };

export default function SceneIcon({ app }: { app: keyof typeof icons | "switcher" }) {
  return (
    <span
      aria-hidden="true"
      data-scene-icon={app}
      className="not-prose mr-2 inline-flex size-[1.85em] shrink-0 items-center justify-center align-middle"
    >
      {app === "switcher" ? (
        <span className="flex size-[82%] items-center justify-center rounded-[27%] bg-linear-to-b from-white/20 to-white/5 font-sans text-[1.02em] font-medium leading-none text-white ring-1 ring-inset ring-white/20">
          ⌘
        </span>
      ) : (
        <Image src={icons[app]} width={40} height={40} alt="" className="size-full object-contain" />
      )}
    </span>
  );
}
