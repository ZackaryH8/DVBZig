<script lang="ts">
	import Page from '../components/Page.svelte';
	import OptionList, { type Option } from '../components/OptionList.svelte';
	import { planner } from '../lib/pages.svelte';
	import type { RemoteCommand } from '../lib/remote';
	import { channelById, clock, guide, isFavourite, isRadio, removeReminder, rx, say, toggleFavourite } from '../lib/receiver.svelte';
	import { dayName } from '../lib/time';

	let index = $state(0);

	const reminderOptions = $derived<Option[]>(
		rx.reminders.map((reminder) => {
			const channel = channelById(reminder.channelId);
			return {
				label: reminder.title,
				cells: [`${dayName(reminder.start, rx.now)} ${clock(reminder.start)}`, channel?.name ?? '', ''],
				run: () => openReminder(reminder.programmeId),
			};
		}),
	);

	const favouriteOptions = $derived<Option[]>(
		rx.channels.map((channel) => ({
			label: `${channel.logical_channel_number ?? '—'}   ${channel.name}${isRadio(channel) ? ' (radio)' : ''}`,
			cells: [isFavourite(channel) ? '★ FAVOURITE' : '', ''],
			dim: !isFavourite(channel),
			run: () => toggleFavourite(channel),
		})),
	);

	const options = $derived(planner.tab === 'reminders' ? reminderOptions : favouriteOptions);
	const reminder = $derived(planner.tab === 'reminders' ? rx.reminders[index] : undefined);
	const favourite = $derived(planner.tab === 'favourites' ? rx.channels[index] : undefined);

	async function openReminder(programmeId: string) {
		const item = rx.reminders.find((candidate) => candidate.programmeId === programmeId);
		const channel = item ? channelById(item.channelId) : null;
		if (!item || !channel) return;
		await guide.ensure(item.start, item.start + 1);
		const entry = guide.entries(channel.id).find((candidate) => candidate.programme.id === programmeId);
		if (!entry) {
			say('That programme is no longer in the guide');
			return;
		}
		rx.info = { channel, entry };
		rx.infoReturn = 'planner';
		rx.surface = 'info';
	}

	function switchTab() {
		planner.tab = planner.tab === 'reminders' ? 'favourites' : 'reminders';
		index = 0;
	}

	export function handle(command: RemoteCommand): boolean {
		switch (command.type) {
			case 'up':
				index = Math.max(0, index - 1);
				return true;
			case 'down':
				index = Math.min(options.length - 1, index + 1);
				return true;
			case 'channel-up':
				index = Math.max(0, index - 9);
				return true;
			case 'channel-down':
				index = Math.min(options.length - 1, index + 9);
				return true;
			case 'left':
			case 'right':
				switchTab();
				return true;
			case 'select':
				options[index]?.run();
				return true;
			case 'red':
				if (reminder) {
					removeReminder(reminder.programmeId);
					say(`Reminder deleted: ${reminder.title}`);
				}
				return true;
			case 'green':
			case 'favourite':
				if (favourite) toggleFavourite(favourite);
				return true;
			case 'back':
				rx.surface = 'menu';
				return true;
			default:
				return false;
		}
	}
</script>

<Page
	layout="wide"
	title="Planner"
	keys={planner.tab === 'reminders'
		? [{ colour: 'red', label: 'Delete Reminder', run: () => handle({ type: 'red' }) }]
		: [{ colour: 'green', label: 'Favourite On/Off', run: () => handle({ type: 'green' }) }]}
	hint="Press SELECT to view"
>
	{#snippet intro()}
		{#if planner.tab === 'reminders'}
			<h2>{reminder ? reminder.title : 'Reminders'}</h2>
			<p>
				{#if reminder}
					<b>{dayName(reminder.start, rx.now)} {clock(reminder.start)} – {clock(reminder.end)}</b>
					{channelById(reminder.channelId)?.name ?? ''}. Press SELECT for details, or red to delete this reminder.
				{:else}
					You have no reminders. In the TV Guide, highlight a programme that has not started yet and press red to be reminded when it begins.
				{/if}
			</p>
		{:else}
			<h2>Favourite channels</h2>
			<p>Press SELECT or green to add or remove a channel. Favourites have their own group in the TV Guide. You have {rx.favourites.length}.</p>
		{/if}
	{/snippet}

	<nav class="rx-tabs">
		<button class="rx-tab" class:active={planner.tab === 'reminders'} onclick={() => { planner.tab = 'reminders'; index = 0; }}>Reminders ({rx.reminders.length})</button>
		<button class="rx-tab" class:active={planner.tab === 'favourites'} onclick={() => { planner.tab = 'favourites'; index = 0; }}>Favourite channels ({rx.favourites.length})</button>
	</nav>
	{#if options.length}
		<OptionList {options} bind:index visible={8} columns={planner.tab === 'reminders' ? ['21%', '20%', '16%'] : ['21%', '16%']} />
	{:else}
		<p class="rx-empty">No reminders yet.</p>
	{/if}
</Page>
