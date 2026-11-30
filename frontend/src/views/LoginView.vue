<script setup>
import { ref } from 'vue'
import { useRouter, useRoute } from 'vue-router'
import nvsuLogo from '@/assets/nvsu-logo.png'

const router = useRouter()
const route = useRoute()
const selectedRole = ref('')
const roles = [
  { value: 'administrator', title: 'Admin', description: 'Manage user accounts, vehicles, drivers, system settings, and audit logs.', icon: 'M12 3 4.5 7v5c0 4.5 3.2 7.7 7.5 9 4.3-1.3 7.5-4.5 7.5-9V7L12 3Zm-3 9 2 2 4-4' },
  { value: 'staff', title: 'Staff', description: 'Emergency access for operational administration, excluding user accounts and audit logs.', icon: 'M20 21v-2a4 4 0 0 0-4-4H8a4 4 0 0 0-4 4v2M12 11a4 4 0 1 0 0-8 4 4 0 0 0 0 8z' },
  { value: 'faculty', title: 'User', description: 'Request official trips, and track your trip status and schedule.', icon: 'M12 3 2.5 8 12 13l9.5-5L12 3Zm-6 8.2V16l6 3 6-3v-4.8' },
]

function chooseRole(role) {
  selectedRole.value = role
  // Selecting an account type immediately opens the original sign-in page.
  router.push({ name: 'login.form', query: { ...route.query, role } })
}
</script>

<template>
  <section class="mx-auto w-full max-w-3xl">
    <div class="mb-6 flex flex-col items-center text-center sm:mb-8">
      <img :src="nvsuLogo" alt="Nueva Vizcaya State University seal" class="mb-3 h-16 w-16 object-contain sm:mb-4 sm:h-20 sm:w-20" />
      <p class="text-xs font-bold uppercase tracking-[0.18em] text-primary-800">Nueva Vizcaya State University</p>
      <h1 class="mt-2 text-2xl font-bold text-ink sm:mt-3 sm:text-3xl">Welcome to CampusGlide</h1>
      <p class="mt-2 max-w-md text-sm leading-6 text-ink-muted">Choose your account type to sign in.</p>
    </div>

    <!-- Phones: compact cards with the icon beside the text. Wider screens: three tall cards. -->
    <div class="grid gap-3 sm:grid-cols-3 sm:gap-4">
      <button
        v-for="role in roles"
        :key="role.value"
        type="button"
        class="group flex h-full items-start gap-4 rounded-2xl border-2 p-4 text-left sm:min-h-44 sm:flex-col sm:gap-0 sm:p-5 transition duration-200 hover:-translate-y-0.5 hover:border-primary-500 hover:shadow-md focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-400"
        :class="selectedRole === role.value ? 'border-primary-600 bg-primary-50 shadow-sm' : 'border-slate-200 bg-white'"
        :aria-pressed="selectedRole === role.value"
        @click="chooseRole(role.value)"
      >
        <span class="flex h-10 w-10 shrink-0 items-center justify-center rounded-xl sm:mb-4 sm:h-12 sm:w-12" :class="selectedRole === role.value ? 'bg-primary-700 text-white' : 'bg-primary-50 text-primary-800'">
          <svg class="h-5 w-5 sm:h-6 sm:w-6" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path :d="role.icon" /></svg>
        </span>
        <span class="block min-w-0">
          <span class="block text-base font-bold text-ink sm:min-h-6">{{ role.title }}</span>
          <span class="mt-1 block text-sm leading-5 text-ink-muted sm:mt-2 sm:min-h-20">{{ role.description }}</span>
        </span>
      </button>
    </div>

    <p class="mt-5 text-center text-xs text-ink-muted">Need an account? Contact a CampusGlide administrator.</p>
  </section>
</template>

