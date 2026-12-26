import { defineConfig } from 'astro/config';
import starlight from '@astrojs/starlight';
import { BASE_PATH, REPO_URL, SITE_ORIGIN } from './src/lib/site.mjs';

export default defineConfig({
	site: SITE_ORIGIN,
	base: BASE_PATH,
	outDir: '../../public',
	integrations: [
		starlight({
			title: 'Celer',
			description: 'Runtime-schema binary networking for Roblox.',
			logo: {
				src: './src/assets/celer-mark.svg',
				alt: 'Celer',
			},
			favicon: '/favicon.svg',
			social: [
				{
					icon: 'github',
					label: 'GitHub',
					href: REPO_URL,
				},
			],
			customCss: [
				'@fontsource/ibm-plex-sans/400.css',
				'@fontsource/ibm-plex-sans/500.css',
				'@fontsource/ibm-plex-sans/600.css',
				'@fontsource/ibm-plex-sans/700.css',
				'@fontsource/ibm-plex-mono/400.css',
				'@fontsource/ibm-plex-mono/500.css',
				'@fontsource/ibm-plex-mono/600.css',
				'./src/styles/custom.css',
			],
			expressiveCode: {
				themes: ['github-dark-default', 'github-light-default'],
				useStarlightUiThemeColors: true,
				styleOverrides: {
					borderRadius: '0.5rem',
					codeFontFamily: "'IBM Plex Mono', ui-monospace, SFMono-Regular, Menlo, Consolas, monospace",
				},
			},
			markdown: {
				processedDirs: ['./src/content/fragments/'],
			},
			sidebar: [
				{
					label: 'Start Here',
					items: [
						{ label: 'Overview', link: '/' },
						{ label: 'Getting started', slug: 'getting-started' },
						{ label: 'Player-state example', slug: 'example' },
					],
				},
				{
					label: 'Reference',
					items: [
						{ label: 'API reference', slug: 'api' },
						{ label: 'Schema check', slug: 'schema-check' },
						{ label: 'Upgrading', slug: 'upgrading' },
					],
				},
				{
					label: 'Internals & Data',
					items: [
						{ label: 'Benchmarks', slug: 'benchmarks' },
						{ label: 'Benchmark history', slug: 'benchmark-history' },
						{ label: 'Design', slug: 'design' },
						{ label: 'Changelog', slug: 'changelog' },
					],
				},
			],
		}),
	],
});
