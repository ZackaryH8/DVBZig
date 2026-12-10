<script lang="ts">
	import { onMount, untrack } from 'svelte';
	import TopBar from '../components/TopBar.svelte';
	import { hostRemote, hostServerPicker, lastUsername, openServerPicker, pairing, rx, signIn } from '../lib/receiver.svelte';

	let username = $state(lastUsername());
	let password = $state('');
	let busy = $state(false);
	let userField: HTMLInputElement | undefined = $state();
	let passField: HTMLInputElement | undefined = $state();
	let button: HTMLButtonElement | undefined = $state();
	let serverButton: HTMLButtonElement | undefined = $state();

	// Focus once, when the form appears. Reading `username` inside an effect
	// would re-run it on every keystroke and pull focus to the password box.
	onMount(() => {
		(untrack(() => username) ? passField : userField)?.focus();
	});

	async function submit() {
		if (busy || !username.trim() || !password) return;
		busy = true;
		await signIn(username.trim(), password);
		password = '';
		busy = false;
	}

	/// A TV remote has no Tab key, and arrows inside a text box only move
	/// the cursor, so move between the fields explicitly.
	function keydown(event: KeyboardEvent) {
		const order = [userField, passField, button, serverButton].filter((item): item is HTMLInputElement | HTMLButtonElement => Boolean(item));
		const at = order.indexOf(document.activeElement as HTMLInputElement);
		if (event.key === 'ArrowDown' || (event.key === 'Enter' && at === 0)) {
			event.preventDefault();
			order[Math.min(at + 1, order.length - 1)]?.focus();
		} else if (event.key === 'ArrowUp') {
			event.preventDefault();
			order[Math.max(at - 1, 0)]?.focus();
		}
	}
</script>

<div class="rx-backdrop"></div>
<TopBar title={pairing ? 'Set up DVBZig TV' : 'Welcome'} />
<div class="wrap">
	<!-- svelte-ignore a11y_no_noninteractive_element_interactions -->
	<form
		class="box"
		onkeydown={keydown}
		onsubmit={(event) => {
			event.preventDefault();
			void submit();
		}}
	>
		{#if pairing}
			<ol class="steps" aria-label="Setting up">
				<li class="done"><span aria-hidden="true">✓</span>Choose a server</li>
				<li class="now" aria-current="step"><span aria-hidden="true">2</span>Sign in</li>
			</ol>
		{/if}
		<h1>Sign in to DVBZig</h1>
		<p>Use the same username and password as the DVBZig web console. Ask whoever set up DVBZig if you do not have one.</p>
		<label>Username<input bind:this={userField} bind:value={username} autocomplete="username" autocapitalize="off" spellcheck="false" enterkeyhint="next" /></label>
		<label>Password<input bind:this={passField} bind:value={password} type="password" autocomplete="current-password" enterkeyhint="go" /></label>
		{#if hostRemote.keyboard}<p class="tip">{hostRemote.keyboard}. Use ▲ ▼ to move between the boxes.</p>{/if}
		{#if rx.signInError}<p class="error" role="alert">{rx.signInError}</p>{/if}
		<button bind:this={button} class="go" disabled={busy}>{busy ? 'Signing in…' : 'Sign in'}</button>
		{#if hostServerPicker}
			<button bind:this={serverButton} type="button" class="other" onclick={openServerPicker}>{pairing ? 'Choose a different server' : 'Use a different server'} <span>{window.location.host}</span></button>
		{/if}
	</form>
</div>

<style>
	.wrap { position: absolute; inset: 8cqh 0 0; display: grid; place-items: center; }
	.box { width: 50cqw; padding: 3.5cqh 3cqw; border: 1px solid var(--rx-line); background: linear-gradient(180deg, #1564b8f2, #0a3f87f2); box-shadow: 0 2cqh 6cqh #0008; }
	h1 { margin: 0 0 1cqh; font-size: 3.6cqh; font-weight: 600; }
	p { margin: 0 0 2.4cqh; color: var(--rx-soft); font-size: 2.2cqh; line-height: 1.4; }
	label { display: grid; gap: 0.8cqh; margin-bottom: 2cqh; font-size: 2.3cqh; }
	input { height: 6.4cqh; padding: 0 1.2cqw; border: 1px solid #3d7cc4; border-radius: 0; background: #062b66; color: #fff; font-size: 2.8cqh; }
	input:focus { border-color: var(--rx-yellow); outline: 0.3cqh solid var(--rx-yellow); }
	.steps { display: flex; gap: 2.4cqw; margin: 0 0 2.6cqh; padding: 0; list-style: none; font-size: 2.2cqh; color: var(--rx-soft); }
	.steps li { display: flex; align-items: center; gap: 0.8cqw; }
	.steps span { display: grid; place-items: center; width: 3.4cqh; height: 3.4cqh; border: 0.25cqh solid currentColor; border-radius: 50%; font-size: 1.9cqh; font-weight: 700; }
	.steps .now { color: #fff; font-weight: 600; }
	.steps .now span { border-color: var(--rx-yellow); background: var(--rx-yellow); color: var(--rx-ink); }
	.tip { margin: -0.8cqh 0 2cqh; font-size: 2cqh; }
	.error { color: #ffd0cc; font-weight: 600; }
	.go { width: 100%; height: 6.6cqh; margin-top: 0.6cqh; border: 0; border-radius: 0; background: var(--rx-tab); font-size: 2.8cqh; font-weight: 700; }
	.go:focus, .go:hover { background: var(--rx-chosen); color: var(--rx-ink); }
	.go:disabled { opacity: 0.6; }
	.other { display: flex; justify-content: space-between; align-items: center; width: 100%; height: 5.4cqh; margin-top: 1.4cqh; padding: 0 1.2cqw; border: 1px solid #3d7cc4; border-radius: 0; background: none; color: #fff; font-size: 2.3cqh; }
	.other span { color: var(--rx-soft); }
	.other:focus, .other:hover { border-color: var(--rx-yellow); background: var(--rx-chosen); color: var(--rx-ink); }
	.other:focus span, .other:hover span { color: var(--rx-ink); }
</style>
