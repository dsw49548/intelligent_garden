import { test, expect } from 'vitest'
import { calculateStatus, getDefaultThresholds } from './storage.js'

const th = getDefaultThresholds()
const good = { soil_moisture: 50, air_temp_c: 22, air_humidity: 55, light_lux: 1000 }

test('all parameters in range give OK', () => {
  expect(calculateStatus(good, th)).toBe('OK')
})

test('values equal to thresholds give OK', () => {
  const measurement = { soil_moisture: 30, air_temp_c: 28, air_humidity: 40, light_lux: 5000 }
  expect(calculateStatus(measurement, th)).toBe('OK')
})

test('one parameter out of range gives WARN', () => {
  expect(calculateStatus({ ...good, soil_moisture: 10 }, th)).toBe('WARN')
})

test('two parameters out of range give BAD', () => {
  expect(calculateStatus({ ...good, soil_moisture: 10, air_temp_c: 35 }, th)).toBe('BAD')
})

test('all parameters out of range give BAD', () => {
  const measurement = { soil_moisture: 10, air_temp_c: 35, air_humidity: 90, light_lux: 10 }
  expect(calculateStatus(measurement, th)).toBe('BAD')
})

test('no measurement gives NO DATA', () => {
  expect(calculateStatus(null, th)).toBe('NO DATA')
})
