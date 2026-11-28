/// Small bits of page state other pages set before switching to them.
export const planner = $state({ tab: 'reminders' as 'reminders' | 'favourites' });

/// Kept outside the Search page so a query survives a trip to Programme Info.
export const search = $state({ query: '', focus: 'keys' as 'keys' | 'results', row: 0, col: 0, index: 0 });
