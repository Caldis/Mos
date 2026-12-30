"use client";

import {
  createContext,
  useContext,
  useEffect,
  useLayoutEffect,
  useMemo,
  useState,
} from "react";

import { de } from "./de";
import {
  DEFAULT_LANGUAGE,
  LANGUAGE_STORAGE_KEY,
  clearI18nPendingGate,
  detectPreferredLanguage,
  type Language,
} from "./detect";
import { el } from "./el";
import { en } from "./en";
import { id } from "./id";
import { ja } from "./ja";
import { ko } from "./ko";
import { pl } from "./pl";
import { ru } from "./ru";
import { tr } from "./tr";
import { uk } from "./uk";
import { zh } from "./zh";
import { zhHant } from "./zh-Hant";

export type { Language };
export type Translations = typeof en;

const TRANSLATIONS_BY_LANGUAGE: Record<Language, Translations> = {
  en,
  zh,
  "zh-Hant": zhHant,
  ja,
  ko,
  ru,
  de,
  pl,
  el,
  tr,
  uk,
  id,
};

const useIsomorphicLayoutEffect =
  typeof window !== "undefined" ? useLayoutEffect : useEffect;

interface I18nContextType {
  language: Language;
  t: Translations;
  setLanguage: (lang: Language) => void;
}

const I18nContext = createContext<I18nContextType | null>(null);

export function I18nProvider({ children }: { children: React.ReactNode }) {
  const [language, setLanguage] = useState<Language>(DEFAULT_LANGUAGE);
  const [resolved, setResolved] = useState(false);

  const translations = useMemo(() => {
    return TRANSLATIONS_BY_LANGUAGE[language] ?? en;
  }, [language]);

  useIsomorphicLayoutEffect(() => {
    const desiredLanguage = detectPreferredLanguage();

    setLanguage(desiredLanguage);
    setResolved(true);
  }, []);

  useIsomorphicLayoutEffect(() => {
    if (!resolved) return;

    try {
      localStorage.setItem(LANGUAGE_STORAGE_KEY, language);
    } catch {
      // ignore
    }
    try {
      document.documentElement.lang = language;
    } catch {
      // ignore
    }
    // Clear the pre-paint gate only after React has committed the resolved locale to the DOM.
    clearI18nPendingGate();
  }, [language, resolved]);

  const contextValue = useMemo(
    () => ({ language, t: translations, setLanguage }),
    [language, translations],
  );

  return (
    <I18nContext.Provider value={contextValue}>
      {children}
    </I18nContext.Provider>
  );
}

export function useI18n() {
  const context = useContext(I18nContext);
  if (!context) {
    throw new Error("useI18n must be used within an I18nProvider");
  }
  return context;
}
