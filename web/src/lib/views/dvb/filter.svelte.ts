/// Shared between the DVB input tabs, so a mux row can open the Services tab
/// already filtered to that mux.
export const servicesFilter = $state<{ mux: string }>({ mux: '' });
