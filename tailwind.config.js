/** @type {import('tailwindcss').Config} */
export default {
  content: ['./index.html', './src/**/*.{ts,tsx}'],
  theme: {
    extend: {
      fontFamily: {
        cairo: ['Cairo', 'Tahoma', 'sans-serif'],
        led: ['"Share Tech Mono"', 'ui-monospace', 'monospace'],
      },
      colors: {
        ink: '#100818',
        plum: '#2a1248',
        gold: '#f0c14a',
      },
      boxShadow: {
        gold: '0 0 24px rgba(240, 193, 74, 0.35)',
      },
    },
  },
  plugins: [],
}
