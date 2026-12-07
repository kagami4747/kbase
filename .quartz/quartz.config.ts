import { QuartzConfig } from "./quartz/cfg"
import * as Plugin from "./quartz/plugins"

/**
 * Quartz 4 Configuration
 *
 * See https://quartz.jzhao.xyz/configuration for more information.
 */
const config: QuartzConfig = {
  configuration: {
    pageTitle: "广告策略引擎知识库",
    pageTitleSuffix: "",
    enableSPA: true,
    enablePopovers: true,
    analytics: null,
    locale: "zh-CN",
    baseUrl: "__BASE_URL__", // 由 deploy.yml 在构建时替换为 <owner>.github.io/<repo>
    ignorePatterns: ["private", "templates", ".obsidian", ".quartz", ".github", "scripts"],
    defaultDateType: "modified",
    theme: {
      fontOrigin: "local",
      cdnCaching: true,
      typography: {
        header: "Inter",
        body: "Inter",
        code: "SF Mono",
      },
      colors: {
        lightMode: {
          light: "#ffffff",
          lightgray: "#e9e9eb",
          gray: "#8e8e93",
          darkgray: "#2b2b2e",
          dark: "#1a1a1c",
          secondary: "#7c4dff",
          tertiary: "#a58bff",
          highlight: "rgba(124, 77, 255, 0.07)",
          textHighlight: "#ffe56688",
        },
        darkMode: {
          light: "#1e1e1e",
          lightgray: "#363636",
          gray: "#8a8a8a",
          darkgray: "#dadada",
          dark: "#f2f2f2",
          secondary: "#a78bfa",
          tertiary: "#8b6cf0",
          highlight: "rgba(167, 139, 250, 0.12)",
          textHighlight: "#8a6d0088",
        },
      },
    },
  },
  plugins: {
    transformers: [
      Plugin.FrontMatter(),
      Plugin.CreatedModifiedDate({
        priority: ["frontmatter", "git", "filesystem"],
      }),
      Plugin.SyntaxHighlighting({
        theme: {
          light: "github-light",
          dark: "github-dark",
        },
        keepBackground: false,
      }),
      Plugin.ObsidianFlavoredMarkdown({ enableInHtmlEmbed: false }),
      Plugin.GitHubFlavoredMarkdown(),
      Plugin.TableOfContents(),
      Plugin.CrawlLinks({ markdownLinkResolution: "shortest" }),
      Plugin.Description(),
    ],
    filters: [Plugin.RemoveDrafts(), Plugin.ExplicitPublish()],
    emitters: [
      Plugin.AliasRedirects(),
      Plugin.ComponentResources(),
      Plugin.ContentPage(),
      Plugin.FolderPage(),
      Plugin.TagPage(),
      Plugin.ContentIndex({
        enableSiteMap: true,
        enableRSS: true,
      }),
      Plugin.Assets(),
      Plugin.Static(),
      Plugin.Favicon(),
      Plugin.NotFoundPage(),
    ],
  },
}

export default config
