import { defineStore } from 'pinia'
import api, { unwrap } from '@/lib/api'
import { useNotificationStore } from '@/stores/notifications'

export const useVehicleRequestStore = defineStore('vehicleRequests', {
  state: () => ({
    items: [],
    current: null,
    meta: null,
    loading: false,
    fetchSequence: 0,
    filters: {
      status: '',
      trip_type: '',
      month: '',
      year: '',
      search: '',
      page: 1,
    },
  }),

  // Removed the `countByStatus` getter: it counted only the current page,
  // so the dashboard numbers were wrong. See fetchSummary() below.

  actions: {
    async fetch(overrides = {}) {
      const requestId = ++this.fetchSequence
      this.loading = true
      this.filters = { ...this.filters, ...overrides }
      const filters = { ...this.filters }

      try {
        const { data } = await api.get('/vehicle-requests', {
          params: {
            status: filters.status || undefined,
            trip_type: filters.trip_type || undefined,
            month: filters.month || undefined,
            year: filters.year || undefined,
            search: filters.search || undefined,
            page: filters.page,
          },
        })

        if (requestId === this.fetchSequence) {
          // The backend filters by status and trip_type, so nothing is filtered here.
          this.items = data.data ?? []
          this.meta = data.meta ?? null
        }
        return data.data ?? []
      } finally {
        if (requestId === this.fetchSequence) this.loading = false
      }
    },

    async find(id) {
      this.loading = true
      try {
        const response = await api.get(`/vehicle-requests/${id}`)
        this.current = unwrap(response)
        return this.current
      } finally {
        this.loading = false
      }
    },

    async create(payload) {
      const response = await api.post('/vehicle-requests', payload)
      return unwrap(response)
    },

    async update(id, payload) {
      const response = await api.put(`/vehicle-requests/${id}/edit`, payload)
      return unwrap(response)
    },

    // status is 'approved' or 'disapproved'. 'remarks' is required when disapproving.
    async updateStatus(id, payload) {
      const response = await api.patch(`/vehicle-requests/${id}/status`, payload)
      // Update the sidebar numbers right after a decision.
      useNotificationStore().refresh()
      return unwrap(response)
    },

    // Numbers and upcoming trips for the dashboard.
    // Counts come from meta.total, so they include every page.
    // This does not touch `items` or `filters`, which belong to the list page.
    // One call: the counts and the five newest upcoming pending requests.
    async fetchSummary(search = '') {
      const summary = unwrap(
        await api.get('/dashboard/summary', { params: { search: search.trim() || undefined } }),
      )

      return {
        counts: {
          pending: summary?.counts?.pending ?? 0,
          approved: summary?.counts?.approved ?? 0,
          disapproved: summary?.counts?.disapproved ?? 0,
        },
        upcoming: summary?.upcoming ?? [],
      }
    },
  },
})
