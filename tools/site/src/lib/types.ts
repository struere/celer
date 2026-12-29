export type BenchMode = 'interpreted' | 'native';

export interface WorkloadMeta {
	name: string;
	description: string;
}

export interface BaselineRow {
	suite: 'core' | 'receive' | 'fivearg';
	mode: BenchMode;
	test: string;
	frames: number;
	median_ms: number;
	p10_ms: number;
	p90_ms: number;
	encode_ms: number;
	decode_ms: number;
	fps: number;
	bytes_per_msg: number;
	alloc_kb_per_frame: number;
}

export interface RivalRow {
	lib: string;
	displayName: string;
	mode: BenchMode;
	test: string;
	status: string;
	rounds: number;
	frames: number;
	fire_ms: number;
	fire_p99: number;
	flush_ms: number;
	flush_p99: number;
	decode_ms: number;
	decode_p99: number;
	total_ms: number;
	total_p99: number;
	fps: number;
	bytes_per_msg: number;
	zstd_bytes_per_msg: number;
	total_mean: number;
	same: string;
	error: string;
}

export interface StudioEntry {
	library: string;
	shortName: string;
	isCeler: boolean;
	runs: number[];
	medianFps: number;
}

export interface StudioWorkload {
	test: string;
	entries: StudioEntry[];
}

export interface HeavyStressEntry {
	label: string;
	isCeler: boolean;
	/** The Celer of the session the table records; the one that is highlighted. */
	isCurrent: boolean;
	medianFps: number;
	meanFps: number;
	minFps: number;
	maxFps: number;
}

export interface HeavyStressWorkload {
	test: string;
	title: string;
	scale: number;
	entries: HeavyStressEntry[];
}

export interface ReceiveModeMeta {
	test: string;
	schema: string;
	summary: string;
}

export interface LibraryMeta {
	id: string;
	displayName: string;
}

/** One raw CSV offered for download from the benchmarks page. */
export interface CsvDownload {
	filename: string;
	href: string;
	label: string;
	description: string;
	rows: number;
	bytes: number;
}

export interface BenchmarksData {
	version: string;
	/** The version the Lune baseline was measured on. */
	baselineVersion: string;
	repoUrl: string;
	workloads: WorkloadMeta[];
	receiveModes: ReceiveModeMeta[];
	baseline: BaselineRow[];
	rivals: {
		/** The Celer release rivals.csv was recorded for (benchmarks/results/rivals.meta.json). */
		version: string;
		date: string;
		luneblox: string;
		rounds: number;
		frames: number;
		totalLibs: number;
		serializedCount: number;
		libraries: LibraryMeta[];
		rows: RivalRow[];
	};
	studio: {
		sessionNote: string;
		/** Celer's version and the date of the Studio session in docs/DESIGN.md. */
		celerVersion: string;
		date: string;
		runs: number;
		rounds: number;
		firesPerFrame: number;
		heavyFiresPerFrame: number;
		workloads: StudioWorkload[];
		heavyStress: HeavyStressWorkload[];
	};
	downloads: CsvDownload[];
}

export interface QuickStartTab {
	id: string;
	label: string;
	title: string;
	code: string;
}

export interface QuickStartData {
	tabs: QuickStartTab[];
	lead: string;
}

export interface ExampleFile {
	path: string;
	label: string;
	role: string;
	code: string;
}

export interface ExampleFilesData {
	files: ExampleFile[];
}
