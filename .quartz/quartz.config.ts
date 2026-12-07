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
        header: "PingFang SC",
        body: "PingFang SC",
        code: "SF Mono",
      },
      colors: {
        lightMode: {
          light: "#faf9f5",
          lightgray: "#ebe8de",
          gray: "#b5b0a1",
          darkgray: "#4a4740",
          dark: "#1f1e1a",
          secondary: "#c15f3c",
          tertiary: "#d4a27f",
          highlight: "rgba(193, 95, 60, 0.08)",
          textHighlight: "#f3dcc088",
        },
        darkMode: {
          light: "#1f1e1b",
          lightgray: "#34322d",
          gray: "#6b675e",
          darkgray: "#cfcbc0",
          dark: "#f4f1e8",
          secondary: "#e08a66",
          tertiary: "#c9a07c",
          highlight: "rgba(224, 138, 102, 0.12)",
          textHighlight: "#8a502f88",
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
