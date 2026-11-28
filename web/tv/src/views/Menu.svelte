<script lang="ts">
	/// The main menu: big tabs across the panel, each with its own short list.
	import Page from '../components/Page.svelte';
	import OptionList, { type Option } from '../components/OptionList.svelte';
	import type { RemoteCommand } from '../lib/remote';
	import { categories, channelsIn, rx, signOut, showAlert, type Surface } from '../lib/receiver.svelte';
	import { planner } from '../lib/pages.svelte';

	interface Section {
		key: string;
		label: string;
		blurb: string;
		options: (Option & { blurb: string })[];
	}

	let tab = $state(0);
	let index = $state(0);
	let focus = $state<'tabs' | 'list'>('tabs');

	function go(surface: Surface) {
		rx.surface = surface;
	}

	const sections = $derived<Section[]>([
		{
			key: 'guide',
			label: 'TV Guide',
			blurb: 'See what is on now and over the coming week, sorted into channel groups.',
			options: categories.map((category) => ({
				label: category.label,
				side: `${channelsIn(category.key).length}`,
				blurb: category.blurb,
				run: () => {
					rx.guideCategory = category.key;
					go('guide');
				},
			})),
		},
		{
			key: 'planner',
			label: 'Planner',
			blurb: 'Your reminders and favourite channels, kept on this TV.',
			options: [
				{
					label: 'Reminders',
					side: `${rx.reminders.length}`,
					blurb: 'Programmes you asked to be reminded about. A message appears a minute before each one starts.',
					run: () => {
						planner.tab = 'reminders';
						go('planner');
					},
				},
				{
					label: 'Favourite channels',
					side: `${rx.favourites.length}`,
					blurb: 'Choose the channels that appear in the Favourites group of the TV Guide.',
					run: () => {
						planner.tab = 'favourites';
						go('planner');
					},
				},
			],
		},
		{
			key: 'search',
			label: 'Search',
			blurb: 'Find a programme by its title across the next seven days.',
			options: [
				{ label: 'Search by title', blurb: 'Spell out part of a title with the on-screen letters, or type it on a keyboard.', run: () => go('search') },
				{
					label: 'What is on now',
					blurb: 'Every channel, starting with what is showing right now.',
					run: () => {
						rx.guideCategory = 'all';
						go('guide');
					},
				},
			],
		},
		{
			key: 'settings',
			label: 'Settings',
			blurb: 'How this TV shows the banner and clock, subtitles, and your account.',
			options: [
				{ label: 'Preferences', blurb: 'Banner time, clock style and subtitles.', run: () => go('settings') },
				{
					label: 'Sign out',
					side: rx.user?.username ?? '',
					blurb: 'Sign this TV out of DVBZig. You will need your password to sign back in.',
					run: () =>
						showAlert({
							title: 'Sign out',
							body: `Sign ${rx.user?.username ?? 'this TV'} out of DVBZig on this TV?`,
							actions: [
								{ label: 'Sign out', run: () => void signOut() },
								{ label: 'Cancel', run: () => undefined },
							],
							initial: 1,
						}),
				},
			],
		},
	]);

	const section = $derived(sections[tab]);
	const option = $derived(focus === 'list' ? section.options[index] : null);

	export function handle(command: RemoteCommand): boolean {
		if (focus === 'tabs') {
			if (command.type === 'left') tab = (tab + sections.length - 1) % sections.length;
			else if (command.type === 'right') tab = (tab + 1) % sections.length;
			else if (command.type === 'down' || command.type === 'select') {
				focus = 'list';
				index = 0;
			} else if (command.type === 'back') rx.surface = 'live';
			else return false;
			return true;
		}
		switch (command.type) {
			case 'up':
				if (index === 0) focus = 'tabs';
				else index -= 1;
				return true;
			case 'down':
				index = Math.min(section.options.length - 1, index + 1);
				return true;
			case 'left':
			case 'right':
				tab = (tab + (command.type === 'left' ? sections.length - 1 : 1)) % sections.length;
				index = 0;
				return true;
			case 'select':
				option?.run();
				return true;
			case 'back':
				focus = 'tabs';
				return true;
			default:
				return false;
		}
	}
</script>

<Page title="Home" hint="◀ ▶ choose · ▼ open · SELECT · BACK for TV">
	{#snippet intro()}
		<h2>{option?.label ?? section.label}</h2>
		<p>{option?.blurb ?? section.blurb}</p>
	{/snippet}

	<nav class="rx-tabs">
		{#each sections as item, i (item.key)}
			<button
				class="rx-tab big"
				class:active={i === tab && focus === 'list'}
				class:chosen={i === tab && focus === 'tabs'}
				onclick={() => {
					tab = i;
					focus = 'list';
					index = 0;
				}}>{item.label}</button
			>
		{/each}
	</nav>
	<div class="menu-list">
		<OptionList options={section.options} bind:index active={focus === 'list'} visible={8} />
	</div>
</Page>

<style>
	.big { flex: 1 1 0; font-size: 2.9cqh; }
	.menu-list { width: 52%; }
</style>
